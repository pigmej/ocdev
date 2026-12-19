## Embedded provisioning script for container setup
import std/strutils

const ProvisionScript* = """
set -e

# Retry the actual repositories while the guest network comes up.
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=6 -o APT::Update::Error-Mode=any update
# Ubuntu 26.04 provides the Compose plugin. Older custom images may only
# provide the original package.
compose=docker-compose-v2
if ! apt-cache show "$compose" >/dev/null 2>&1; then compose=docker-compose; fi
apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
    openssh-server \
    docker.io \
    "$compose" \
    curl \
    git \
    ca-certificates \
    sudo

# Create dev user with matching UID (UID_PLACEHOLDER replaced at runtime)
existing_user=$(getent passwd UID_PLACEHOLDER | cut -d: -f1)
if [[ -n "$existing_user" ]]; then
    userdel -r "$existing_user" 2>/dev/null || true
fi
useradd -m -s /bin/bash -u UID_PLACEHOLDER dev
usermod -aG docker dev

# Configure passwordless sudo
echo 'dev ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/dev
chmod 440 /etc/sudoers.d/dev

# Configure SSH
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config

# Enable and start services
systemctl enable ssh docker
systemctl start ssh docker
"""

proc getProvisionScript*(hostUid: int): string =
  ## Return provision script with UID placeholder replaced
  result = ProvisionScript.replace("UID_PLACEHOLDER", $hostUid)
