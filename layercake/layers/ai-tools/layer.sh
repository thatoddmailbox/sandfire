#!/bin/bash
set -e

# Install AI tools (Claude Code)
# This layer supports two authentication methods:
# 1. CLAUDE_CODE_OAUTH_TOKEN in layer.secrets (preferred, lasts a year)
# 2. Credentials fetched from MMDS at runtime (fallback)
#
# You can get a Claude Code OAuth token by running `claude setup-token` and following the instructions.

SANDFIRE_HOME="/home/sandfire"

# Configure NOPASSWD sudo for sudo group
echo '%sudo ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/sudo-nopasswd
chmod 440 /etc/sudoers.d/sudo-nopasswd

# Install useful CLI tools for AI coding assistants
apt-get update
apt-get install -y software-properties-common
add-apt-repository -y universe
apt-get update
apt-get install -y \
    expect \
    fd-find \
    tree \
    tmux \
    screen \
    ripgrep

# Configure screen for UTF-8 support
echo 'defutf8 on' > "${SANDFIRE_HOME}/.screenrc"
chown sandfire:sandfire "${SANDFIRE_HOME}/.screenrc"

# Install Node.js and npm
curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
apt-get install -y nodejs

# Install Claude Code native binary directly (without running 'claude install' which needs a TTY)
GCS_BUCKET="https://storage.googleapis.com/claude-code-dist-86c565f3-f756-42ad-8dfa-d59b1c096819/claude-code-releases"

# Detect platform
arch=$(uname -m)
case "$arch" in
    x86_64|amd64) arch="x64" ;;
    arm64|aarch64) arch="arm64" ;;
esac
platform="linux-${arch}"

# Get latest version and download
version=$(curl -fsSL "$GCS_BUCKET/latest")

# Install for sandfire user using official layout:
# - Binary at ~/.local/share/claude/versions/{version}
# - Symlink at ~/.local/bin/claude -> binary (we use claude-bin for wrapper)
CLAUDE_VERSIONS_DIR="${SANDFIRE_HOME}/.local/share/claude/versions"
CLAUDE_BIN_DIR="${SANDFIRE_HOME}/.local/bin"

mkdir -p "$CLAUDE_VERSIONS_DIR"
mkdir -p "$CLAUDE_BIN_DIR"

# Download binary to versions directory (official location)
curl -fsSL -o "${CLAUDE_VERSIONS_DIR}/${version}" "$GCS_BUCKET/$version/$platform/claude"
chmod +x "${CLAUDE_VERSIONS_DIR}/${version}"

# Create claude symlink pointing directly to the versioned binary
ln -sf "${CLAUDE_VERSIONS_DIR}/${version}" "${CLAUDE_BIN_DIR}/claude"

# Create alias to add --dangerously-skip-permissions for isolated VM environment
cat > /etc/profile.d/claude-alias.sh << 'EOF'
alias claude='claude --dangerously-skip-permissions'
export CLAUDE_CODE_EVEN_MORE_DANGEROUSLY_SKIP_PERMISSIONS=1
EOF
chmod 644 /etc/profile.d/claude-alias.sh

# Set ownership for sandfire user
chown -R sandfire:sandfire "${SANDFIRE_HOME}/.local"

# Create base .claude.json settings file (child layers can modify this at build time)
echo '{"hasCompletedOnboarding": true, "bypassPermissionsModeAccepted": true, "effortCalloutDismissed": true, "sonnet45MigrationComplete": true, "sonnet45MigrationTimestamp": 1769408052736, "opus47LaunchSeenCount": 5, "projects": {"/home/sandfire/workspace": {"hasTrustDialogAccepted": true}}}' > "${SANDFIRE_HOME}/.claude.json"
chown sandfire:sandfire "${SANDFIRE_HOME}/.claude.json"

# Also set some useful settings in the claude settings.json file
mkdir -p "${SANDFIRE_HOME}/.claude"
echo '{"cleanupPeriodDays": 99999, "model": "opus[1m]", "respondToBashCommands": false, "statusLine": {"type": "command", "command": "/home/sandfire/.claude/statusline.sh"}, "tui": "default", "skipDangerousModePermissionPrompt": true, "idleCompaction": false, "modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 1000000}}}' > "${SANDFIRE_HOME}/.claude/settings.json"

# Create statusline script that shows context window usage percentage
cat > "${SANDFIRE_HOME}/.claude/statusline.sh" << 'EOF'
#!/bin/bash
input=$(cat)
pct=$(echo "$input" | jq -r '
  if (.context_window.used_percentage // null) != null then
    .context_window.used_percentage | floor
  elif (.context_window.remaining_percentage // null) != null then
    100 - (.context_window.remaining_percentage | floor)
  elif (.context_window.context_window_size // 0) > 0 then
    (((.context_window.current_usage.input_tokens // 0) + (.context_window.current_usage.cache_creation_input_tokens // 0) + (.context_window.current_usage.cache_read_input_tokens // 0)) * 100 / .context_window.context_window_size) | floor
  else
    0
  end
')
echo "${pct}% used"
EOF
chmod +x "${SANDFIRE_HOME}/.claude/statusline.sh"

chown -R sandfire:sandfire "${SANDFIRE_HOME}/.claude"

# If CLAUDE_CODE_OAUTH_TOKEN is set (from layer.secrets), write it to /etc/profile.d/
# so it's available as an environment variable at runtime
if [ -n "$CLAUDE_CODE_OAUTH_TOKEN" ]; then
    echo "Configuring Claude Code OAuth token from layer.secrets"
    cat > /etc/profile.d/claude-oauth.sh << EOF
# Claude Code OAuth token (configured at build time)
export CLAUDE_CODE_OAUTH_TOKEN="$CLAUDE_CODE_OAUTH_TOKEN"
EOF
    chmod 644 /etc/profile.d/claude-oauth.sh
fi

# Create script to fetch Claude credentials from MMDS
cat > /usr/local/bin/sandfire-claude-credentials.sh << 'SCRIPT'
#!/bin/bash
# Fetch Claude Code credentials from Firecracker MMDS
# This runs at boot to configure Claude Code with host credentials
# Skipped if CLAUDE_CODE_OAUTH_TOKEN is configured (from layer.secrets)

# Check if OAuth token is configured (via /etc/profile.d/claude-oauth.sh)
if [ -f /etc/profile.d/claude-oauth.sh ]; then
    echo "Claude Code OAuth token is configured, skipping MMDS credentials fetch"
    exit 0
fi

MMDS_IP="169.254.169.254"
MMDS_IFACE="eth0"

# Add route to MMDS (link-local address needs explicit route)
ip route add ${MMDS_IP}/32 dev ${MMDS_IFACE} 2>/dev/null || true

# Get MMDS V2 token
TOKEN=$(curl -s -X PUT "http://${MMDS_IP}/latest/api/token" \
    -H "X-metadata-token-ttl-seconds: 300" 2>/dev/null)

if [ -z "$TOKEN" ]; then
    echo "Warning: Could not get MMDS token" >&2
    exit 0
fi

# Fetch all sandfire metadata from MMDS
METADATA=$(curl -s "http://${MMDS_IP}/sandfire" \
    -H "X-metadata-token: ${TOKEN}" \
    -H "Accept: application/json" 2>/dev/null)

if [ -z "$METADATA" ]; then
    echo "Warning: Could not fetch MMDS metadata" >&2
    exit 0
fi

# Extract credentials using Python
CREDENTIALS=$(echo "$METADATA" | python3 -c "
import sys, json
data = json.load(sys.stdin)
creds = data.get('claude_credentials')
if creds:
    print(json.dumps(creds))
" 2>/dev/null)

if [ -z "$CREDENTIALS" ] || [ "$CREDENTIALS" = "null" ]; then
    echo "No Claude credentials found in MMDS metadata" >&2
    exit 0
fi

# Set up credentials for both root and sandfire users
for USER_HOME in /root /home/sandfire; do
    if [ -d "$USER_HOME" ]; then
        CLAUDE_DIR="${USER_HOME}/.claude"
        mkdir -p "$CLAUDE_DIR"

        # Write credentials file
        echo "$CREDENTIALS" > "${CLAUDE_DIR}/.credentials.json"
        chmod 600 "${CLAUDE_DIR}/.credentials.json"

        # Set ownership if it's the sandfire user's home
        if [ "$USER_HOME" = "/home/sandfire" ]; then
            chown -R sandfire:sandfire "$CLAUDE_DIR"
        fi

        echo "Configured Claude credentials and settings for $USER_HOME"
    fi
done
SCRIPT
chmod +x /usr/local/bin/sandfire-claude-credentials.sh

# Create systemd service to fetch Claude credentials at boot
cat > /etc/systemd/system/sandfire-claude-credentials.service << 'EOF'
[Unit]
Description=Fetch Claude Code credentials from MMDS
After=network.target sandfire-mmds-motd.service
Wants=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sandfire-claude-credentials.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl enable sandfire-claude-credentials.service

# Install OpenCode coding agent
curl -fsSL https://opencode.ai/install | HOME=/home/sandfire bash -s -- --no-modify-path 2>&1 | cat
chown -R sandfire:sandfire /home/sandfire/.opencode

# Add OpenCode to PATH via profile.d
cat > /etc/profile.d/opencode-path.sh << 'EOF'
export PATH="$HOME/.opencode/bin:$PATH"
EOF
chmod 644 /etc/profile.d/opencode-path.sh

# Create base OpenCode config with schema (child layers can add to this)
OPENCODE_CONFIG_DIR="${SANDFIRE_HOME}/.config/opencode"
mkdir -p "$OPENCODE_CONFIG_DIR"
echo '{"$schema": "https://opencode.ai/config.json", "permission": "allow"}' | jq . > "$OPENCODE_CONFIG_DIR/opencode.json"
chown -R sandfire:sandfire "$OPENCODE_CONFIG_DIR"

# Install Pi coding agent
# The installer prompts via /dev/tty, so use setsid to detach it from the
# terminal, which makes it continue with the default action (install).
# TERM=dumb disables the logo/progress animations.
curl -fsSL -o /tmp/pi-install.sh https://pi.dev/install.sh
runuser -u sandfire -- env HOME="$SANDFIRE_HOME" TERM=dumb \
    PATH="${CLAUDE_BIN_DIR}:${PATH}" \
    setsid -w sh /tmp/pi-install.sh
rm -rf /tmp/pi-install.sh "${SANDFIRE_HOME}/.npm"

# Create base Pi settings (trust project resources without prompting, since the VM is isolated)
echo '{"defaultProjectTrust": "always"}' | jq . > "${SANDFIRE_HOME}/.pi/agent/settings.json"
chown sandfire:sandfire "${SANDFIRE_HOME}/.pi/agent/settings.json"

# Create workspace directory
mkdir -p /home/sandfire/workspace
chown sandfire:sandfire /home/sandfire/workspace

# Clean up
rm -rf /var/cache/apt/archives/* /var/lib/apt/lists/*
