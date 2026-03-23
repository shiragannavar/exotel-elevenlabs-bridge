#!/bin/bash
#
# Deploy Exotel-ElevenLabs Bridge on AWS EC2 + Elastic IP + nginx + Let's Encrypt.
# DuckDNS only supports A records to an IP (not ALB hostnames), so this path fits
# wss:// better than ECS+ALB for *.duckdns.org.
#
# Prerequisites:
#   - AWS CLI configured (same account/region as your key pair)
#   - DuckDNS subdomain created at https://www.duckdns.org — note token + subdomain name
#   - EC2 key pair in the target region (for SSH: scp + remote setup)
#
# Usage:
#   export ELEVENLABS_AGENT_ID="agent_..."
#   export DUCKDNS_DOMAIN="mybridge.duckdns.org"
#   export DUCKDNS_TOKEN="your-duckdns-token"
#   export CERTBOT_EMAIL="you@example.com"
#   export EC2_KEY_NAME="your-keypair-name"   # must exist in AWS_REGION
#   # Optional:
#   export AWS_REGION="${AWS_REGION:-ap-south-1}"
#   export ELEVENLABS_API_KEY="..."
#   export ELEVENLABS_REGION="india"
#   # Non-interactive (skip background-audio prompts; use env defaults below):
#   # export DEPLOY_NONINTERACTIVE=1
#   ./deploy_aws_ec2_duckdns.sh
#
# Optional: put DUCKDNS_DOMAIN, DUCKDNS_TOKEN, CERTBOT_EMAIL, EC2_KEY_NAME in repo .env
# PEM lookup: SSH_KEY_PATH, then ~/.ssh/<EC2_KEY_NAME>.pem, then ~/Downloads/<EC2_KEY_NAME>.pem
#
# If you do not have the key pair .pem file, install the instance with EC2_KEY_NAME as usual
# and set SSH_KEY_PATH to ~/.ssh/id_ed25519 — the script will use EC2 Instance Connect
# to push your public key before scp/ssh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$SCRIPT_DIR/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/.env"
    set +a
fi

AWS_REGION="${AWS_REGION:-ap-south-1}"
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.small}"
INSTANCE_NAME="${INSTANCE_NAME:-exotel-bridge-duckdns}"
SG_NAME="${INSTANCE_NAME}-sg"
ELEVENLABS_REGION="${ELEVENLABS_REGION:-india}"

BRIDGE_PORT="${BRIDGE_PORT:-10002}"

if [ -z "${ELEVENLABS_AGENT_ID:-}" ]; then
    echo "Error: ELEVENLABS_AGENT_ID is not set."
    exit 1
fi
if [ -z "${DUCKDNS_DOMAIN:-}" ]; then
    echo "Error: DUCKDNS_DOMAIN is not set (e.g. mybridge.duckdns.org)."
    exit 1
fi
if [ -z "${DUCKDNS_TOKEN:-}" ]; then
    echo "Error: DUCKDNS_TOKEN is not set (from DuckDNS dashboard)."
    exit 1
fi
if [ -z "${CERTBOT_EMAIL:-}" ]; then
    echo "Error: CERTBOT_EMAIL is not set (for Let's Encrypt)."
    exit 1
fi
if [ -z "${EC2_KEY_NAME:-}" ]; then
    echo "Error: EC2_KEY_NAME is not set (name of an EC2 key pair in $AWS_REGION)."
    exit 1
fi

# Background audio: interactive prompt on a TTY unless DEPLOY_NONINTERACTIVE is set.
# Otherwise keep BG_SOUND_* from the environment / .env, or apply defaults below.
BG_PROMPT_ANSWERED=""
if [ -z "${DEPLOY_NONINTERACTIVE:-}" ] && [ -t 0 ]; then
    echo ""
    echo "Background audio (optional WAV mixed into the call — see BG_SOUND_FILE in README)."
    read -r -p "Enable background audio? [y/N]: " _bg_enable
    case "${_bg_enable:-}" in
        y|Y|yes|YES)
            echo "Choose volume: 1) 0.1   2) 0.2   3) 0.3"
            read -r -p "Enter 1, 2, or 3 [default: 2]: " _bg_choice
            case "${_bg_choice:-2}" in
                1) BG_SOUND_VOLUME=0.1 ;;
                3) BG_SOUND_VOLUME=0.3 ;;
                2|*) BG_SOUND_VOLUME=0.2 ;;
            esac
            BG_SOUND_FILE="${BG_SOUND_FILE:-exotel/assets/office-ambience-loud.wav}"
            ;;
        *)
            BG_SOUND_FILE=""
            BG_SOUND_VOLUME="0.3"
            ;;
    esac
    BG_PROMPT_ANSWERED=1
fi

if [ -z "${BG_PROMPT_ANSWERED:-}" ]; then
    BG_SOUND_FILE="${BG_SOUND_FILE:-exotel/assets/office-ambience-loud.wav}"
    BG_SOUND_VOLUME="${BG_SOUND_VOLUME:-0.2}"
fi

case "$DUCKDNS_DOMAIN" in
    *.duckdns.org) ;;
    *)
        echo "Error: DUCKDNS_DOMAIN should look like name.duckdns.org"
        exit 1
        ;;
esac

DUCK_SUBDOMAIN="${DUCKDNS_DOMAIN%.duckdns.org}"
DUCK_SUBDOMAIN="${DUCK_SUBDOMAIN%.}"

if ! command -v aws &>/dev/null; then
    echo "Error: aws CLI not found."
    exit 1
fi

echo "=============================================="
echo "  AWS EC2 + DuckDNS + wss://"
echo "=============================================="
echo "  Region:       $AWS_REGION"
echo "  Instance:     $INSTANCE_NAME ($INSTANCE_TYPE)"
echo "  DuckDNS:      $DUCKDNS_DOMAIN"
echo "  EL Region:    $ELEVENLABS_REGION"
if [ -n "${BG_SOUND_FILE:-}" ]; then
    echo "  BG sound:     $BG_SOUND_FILE (volume=$BG_SOUND_VOLUME)"
else
    echo "  BG sound:     (disabled)"
fi
echo "=============================================="

# ---------- VPC / subnet ----------
VPC_ID=$(aws ec2 describe-vpcs --region "$AWS_REGION" --filters "Name=isDefault,Values=true" \
    --query "Vpcs[0].VpcId" --output text)
if [ -z "$VPC_ID" ] || [ "$VPC_ID" = "None" ]; then
    echo "Error: No default VPC in $AWS_REGION."
    exit 1
fi

SUBNET_ID=$(aws ec2 describe-subnets --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=default-for-az,Values=true" \
    --query "Subnets[0].SubnetId" --output text)

# ---------- Security group ----------
SG_ID=$(aws ec2 describe-security-groups --region "$AWS_REGION" \
    --filters "Name=group-name,Values=$SG_NAME" "Name=vpc-id,Values=$VPC_ID" \
    --query "SecurityGroups[0].GroupId" --output text 2>/dev/null || true)

if [ -z "$SG_ID" ] || [ "$SG_ID" = "None" ]; then
    echo "Creating security group $SG_NAME..."
    SG_ID=$(aws ec2 create-security-group --region "$AWS_REGION" \
        --group-name "$SG_NAME" --description "exotel bridge duckdns" \
        --vpc-id "$VPC_ID" --query "GroupId" --output text)
    aws ec2 authorize-security-group-ingress --region "$AWS_REGION" --group-id "$SG_ID" \
        --protocol tcp --port 22 --cidr 0.0.0.0/0 --no-cli-pager 2>/dev/null || true
    aws ec2 authorize-security-group-ingress --region "$AWS_REGION" --group-id "$SG_ID" \
        --protocol tcp --port 80 --cidr 0.0.0.0/0 --no-cli-pager 2>/dev/null || true
    aws ec2 authorize-security-group-ingress --region "$AWS_REGION" --group-id "$SG_ID" \
        --protocol tcp --port 443 --cidr 0.0.0.0/0 --no-cli-pager 2>/dev/null || true
fi
echo "  Security group: $SG_ID"

# ---------- Ubuntu 22.04 AMI ----------
AMI_ID=$(aws ec2 describe-images --region "$AWS_REGION" --owners 099720109477 \
    --filters "Name=name,Values=ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*" \
    "Name=state,Values=available" \
    --query "sort_by(Images, &CreationDate)[-1].ImageId" --output text)

if [ -z "$AMI_ID" ] || [ "$AMI_ID" = "None" ]; then
    echo "Error: Could not resolve Ubuntu 22.04 AMI in $AWS_REGION."
    exit 1
fi
echo "  AMI: $AMI_ID"

# ---------- Find or create instance ----------
INSTANCE_ID=$(aws ec2 describe-instances --region "$AWS_REGION" \
    --filters "Name=tag:Name,Values=$INSTANCE_NAME" \
    "Name=instance-state-name,Values=running,pending,stopping,stopped" \
    --query "Reservations[0].Instances[0].InstanceId" --output text 2>/dev/null || true)

if [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "None" ]; then
    echo "Launching EC2 instance..."
    INSTANCE_ID=$(aws ec2 run-instances --region "$AWS_REGION" \
        --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" \
        --key-name "$EC2_KEY_NAME" \
        --subnet-id "$SUBNET_ID" \
        --security-group-ids "$SG_ID" \
        --associate-public-ip-address \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$INSTANCE_NAME}]" \
        --query "Instances[0].InstanceId" --output text)
    echo "  Instance: $INSTANCE_ID — waiting for running..."
    aws ec2 wait instance-running --region "$AWS_REGION" --instance-ids "$INSTANCE_ID"
else
    echo "  Reusing instance: $INSTANCE_ID"
    STATE=$(aws ec2 describe-instances --region "$AWS_REGION" --instance-ids "$INSTANCE_ID" \
        --query "Reservations[0].Instances[0].State.Name" --output text)
    if [ "$STATE" = "stopped" ]; then
        aws ec2 start-instances --region "$AWS_REGION" --instance-ids "$INSTANCE_ID" --no-cli-pager
        aws ec2 wait instance-running --region "$AWS_REGION" --instance-ids "$INSTANCE_ID"
    fi
fi

# ---------- Elastic IP (stable IP for DuckDNS A record) ----------
EIP_ALLOC=$(aws ec2 describe-addresses --region "$AWS_REGION" \
    --filters "Name=instance-id,Values=$INSTANCE_ID" \
    --query "Addresses[0].AllocationId" --output text 2>/dev/null || true)

if [ -z "$EIP_ALLOC" ] || [ "$EIP_ALLOC" = "None" ]; then
    echo "Allocating Elastic IP..."
    EIP_ALLOC=$(aws ec2 allocate-address --region "$AWS_REGION" --domain vpc \
        --query "AllocationId" --output text)
    echo "Associating Elastic IP with instance..."
    aws ec2 associate-address --region "$AWS_REGION" \
        --allocation-id "$EIP_ALLOC" --instance-id "$INSTANCE_ID" --no-cli-pager
fi

EIP_PUBLIC=$(aws ec2 describe-addresses --region "$AWS_REGION" --allocation-ids "$EIP_ALLOC" \
    --query "Addresses[0].PublicIp" --output text)

echo "  Elastic IP: $EIP_PUBLIC"

# ---------- SSH key: .pem, or id_ed25519 + EC2 Instance Connect ----------
SSH_USER="${SSH_USER:-ubuntu}"
USE_INSTANCE_CONNECT=0
if [ -n "${SSH_KEY_PATH:-}" ] && [ -f "$SSH_KEY_PATH" ]; then
    KEY_ARG="$SSH_KEY_PATH"
elif [ -f "$HOME/.ssh/${EC2_KEY_NAME}.pem" ]; then
    KEY_ARG="$HOME/.ssh/${EC2_KEY_NAME}.pem"
elif [ -f "$HOME/Downloads/${EC2_KEY_NAME}.pem" ]; then
    KEY_ARG="$HOME/Downloads/${EC2_KEY_NAME}.pem"
elif [ -f "$HOME/.ssh/id_ed25519" ]; then
    KEY_ARG="$HOME/.ssh/id_ed25519"
    USE_INSTANCE_CONNECT=1
elif [ -f "$HOME/.ssh/id_rsa" ]; then
    KEY_ARG="$HOME/.ssh/id_rsa"
    USE_INSTANCE_CONNECT=1
else
    echo ""
    echo "Error: No SSH private key found."
    echo "  Set SSH_KEY_PATH, or place ${EC2_KEY_NAME}.pem in ~/.ssh/ or ~/Downloads/,"
    echo "  or install ~/.ssh/id_ed25519 and use EC2 Instance Connect (this script will push the key)."
    exit 1
fi

SSH_PUB="${SSH_PUBLIC_KEY_PATH:-${KEY_ARG}.pub}"
if [ "$USE_INSTANCE_CONNECT" = 1 ]; then
    if [ ! -f "$SSH_PUB" ]; then
        echo "Error: Public key not found at $SSH_PUB (needed for EC2 Instance Connect)."
        exit 1
    fi
    INSTANCE_AZ=$(aws ec2 describe-instances --region "$AWS_REGION" --instance-ids "$INSTANCE_ID" \
        --query "Reservations[0].Instances[0].Placement.AvailabilityZone" --output text)
    ec2_instance_connect_push_key() {
        aws ec2-instance-connect send-ssh-public-key --region "$AWS_REGION" \
            --instance-id "$INSTANCE_ID" \
            --availability-zone "$INSTANCE_AZ" \
            --instance-os-user "$SSH_USER" \
            --ssh-public-key "file://$SSH_PUB" --no-cli-pager >/dev/null
    }
    echo "  Using EC2 Instance Connect with $KEY_ARG"
else
    ec2_instance_connect_push_key() { :; }
fi

# ---------- DuckDNS: point subdomain to EIP ----------
echo "Updating DuckDNS A record..."
DD_RES=$(curl -fsS "https://www.duckdns.org/update?domains=${DUCK_SUBDOMAIN}&token=${DUCKDNS_TOKEN}&ip=${EIP_PUBLIC}" || true)
if [ "$DD_RES" != "OK" ]; then
    echo "Warning: DuckDNS update returned '$DD_RES' (expected OK). Fix token/subdomain and re-run."
fi

echo "Waiting for DNS to resolve to $EIP_PUBLIC ..."
for _ in $(seq 1 36); do
    if dig +short "$DUCKDNS_DOMAIN" @8.8.8.8 2>/dev/null | grep -qE "^${EIP_PUBLIC}$"; then
        break
    fi
    sleep 5
done

# ---------- Pack and upload ----------
TMPTAR=$(mktemp /tmp/exotel-bridge-XXXXXX.tar.gz)
tar -czf "$TMPTAR" \
    -C "$SCRIPT_DIR" \
    --exclude='venv' \
    --exclude='__pycache__' \
    --exclude='.git' \
    --exclude='exotel/logs' \
    --exclude='*.pyc' \
    .

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
SSH_TARGET="${SSH_USER}@${EIP_PUBLIC}"

echo "Uploading bundle (SSH key: $KEY_ARG)..."
for _ in $(seq 1 30); do
    ec2_instance_connect_push_key
    if scp -i "$KEY_ARG" "${SSH_OPTS[@]}" \
        "$TMPTAR" "${SSH_TARGET}:~/bridge.tar.gz" 2>/dev/null; then
        break
    fi
    echo "  SSH not ready, retrying..."
    sleep 5
done
rm -f "$TMPTAR"

echo "Running remote setup..."
ec2_instance_connect_push_key
ssh -i "$KEY_ARG" "${SSH_OPTS[@]}" "$SSH_TARGET" \
    env \
        ELEVENLABS_AGENT_ID="$ELEVENLABS_AGENT_ID" \
        ELEVENLABS_API_KEY="${ELEVENLABS_API_KEY:-}" \
        ELEVENLABS_REGION="$ELEVENLABS_REGION" \
        BG_SOUND_FILE="$BG_SOUND_FILE" \
        BG_SOUND_VOLUME="$BG_SOUND_VOLUME" \
        BRIDGE_PORT="$BRIDGE_PORT" \
        DUCKDNS_DOMAIN="$DUCKDNS_DOMAIN" \
        CERTBOT_EMAIL="$CERTBOT_EMAIL" \
    bash -s <<'REMOTE_EOF'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

sudo apt-get update -qq
sudo apt-get install -y -qq python3 python3-pip python3-venv nginx curl dnsutils certbot python3-certbot-nginx

sudo python3 -m venv /opt/exotel-bridge/venv
sudo mkdir -p /opt/exotel-bridge
sudo tar -xzf ~/bridge.tar.gz -C /opt/exotel-bridge
sudo chown -R root:root /opt/exotel-bridge
rm -f ~/bridge.tar.gz
sudo /opt/exotel-bridge/venv/bin/pip install --quiet -r /opt/exotel-bridge/exotel/requirements.txt

sudo tee /etc/systemd/system/exotel-bridge.service >/dev/null <<EOF
[Unit]
Description=Exotel-ElevenLabs Bridge
After=network.target

[Service]
Type=simple
WorkingDirectory=/opt/exotel-bridge
Environment=ELEVENLABS_AGENT_ID=${ELEVENLABS_AGENT_ID}
Environment=ELEVENLABS_API_KEY=${ELEVENLABS_API_KEY:-}
Environment=ELEVENLABS_REGION=${ELEVENLABS_REGION}
Environment=BG_SOUND_FILE=${BG_SOUND_FILE}
Environment=BG_SOUND_VOLUME=${BG_SOUND_VOLUME}
ExecStart=/opt/exotel-bridge/venv/bin/gunicorn \\
    --bind 127.0.0.1:${BRIDGE_PORT} \\
    --worker-class gevent \\
    --workers 1 \\
    --timeout 0 \\
    exotel.bridge:app
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

sudo tee /etc/nginx/conf.d/websocket-map.conf >/dev/null <<'NGINX_MAP'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
NGINX_MAP

sudo tee /etc/nginx/sites-available/exotel-bridge >/dev/null <<'NGINX_SITE'
server {
    listen 80;
    server_name __DUCKDNS_DOMAIN__;

    location / {
        proxy_pass http://127.0.0.1:__BRIDGE_PORT__;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_buffering off;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }
}
NGINX_SITE
sudo sed -i "s|__DUCKDNS_DOMAIN__|$DUCKDNS_DOMAIN|g;s|__BRIDGE_PORT__|$BRIDGE_PORT|g" /etc/nginx/sites-available/exotel-bridge

sudo rm -f /etc/nginx/sites-enabled/default
sudo ln -sf /etc/nginx/sites-available/exotel-bridge /etc/nginx/sites-enabled/exotel-bridge
sudo nginx -t

sudo systemctl daemon-reload
sudo systemctl enable exotel-bridge
sudo systemctl restart exotel-bridge
sleep 2
sudo systemctl reload nginx

sudo certbot --nginx -d "$DUCKDNS_DOMAIN" \
    --non-interactive --agree-tos --email "$CERTBOT_EMAIL" \
    --redirect || { echo "certbot failed — check DNS and nginx"; exit 1; }

echo "Remote setup done."
REMOTE_EOF

echo ""
echo "=============================================="
echo "  Deployment complete"
echo "=============================================="
echo "  Instance:    $INSTANCE_ID"
echo "  Elastic IP:  $EIP_PUBLIC"
echo "  Domain:      https://$DUCKDNS_DOMAIN"
echo ""
echo "  Exotel wss:// URL:"
echo "    wss://$DUCKDNS_DOMAIN/v1/convai/conversation/exotel?agent_id=$ELEVENLABS_AGENT_ID"
echo ""
echo "  Health:      https://$DUCKDNS_DOMAIN/health"
echo "  SSH:         ssh -i $KEY_ARG $SSH_TARGET"
echo "=============================================="
