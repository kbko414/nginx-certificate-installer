#!/usr/bin/env bash

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}Error: root (sudo) နဲ့ run ပေးပါ။${NC}"
  exit 1
fi

pause() {
  echo ""
  read -rp "ဆက်သွားရန် Enter နှိပ်ပါ..." _ </dev/tty
}

ensure_certbot() {
  if ! command -v certbot >/dev/null 2>&1; then
    echo -e "${YELLOW}Certbot ကို install လုပ်နေပါတယ်...${NC}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq certbot
  fi
}

ensure_nginx_deps() {
  if ! command -v nginx >/dev/null 2>&1 || ! command -v certbot >/dev/null 2>&1 || ! dpkg -s python3-certbot-nginx >/dev/null 2>&1; then
    echo -e "${YELLOW}Nginx နဲ့ Certbot ကို install လုပ်နေပါတယ်...${NC}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx certbot python3-certbot-nginx
    systemctl enable --now nginx >/dev/null 2>&1
  fi
}

open_ufw_nginx() {
  if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
    ufw allow 'Nginx Full' >/dev/null 2>&1
  fi
}

open_ufw_port80() {
  if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null 2>&1
  fi
}

issue_nginx_ssl() {
  local domain="$1"
  local email="$2"

  echo -e "${CYAN}[*] $domain အတွက် SSL ထုတ်နေပါတယ်...${NC}"
  if [ -n "$email" ]; then
    certbot --nginx -d "$domain" --non-interactive --agree-tos -m "$email" --redirect
  else
    certbot --nginx -d "$domain" --non-interactive --agree-tos --register-unsafely-without-email --redirect
  fi

  if [ $? -eq 0 ]; then
    echo -e "${GREEN}[✓] အောင်မြင်ပါတယ်: https://$domain${NC}"
  else
    echo -e "${RED}[!] SSL ထုတ်တာ မအောင်မြင်ပါ။ DNS A Record နဲ့ Cloudflare Proxy (Grey Cloud) ကို ပြန်စစ်ပါ။${NC}"
  fi
}

add_domain() {
  local mode="$1" # proxy or static
  ensure_nginx_deps

  echo ""
  read -rp "Domain (ဥပမာ app.example.com): " DOMAIN </dev/tty
  DOMAIN=$(echo "$DOMAIN" | xargs)
  if [ -z "$DOMAIN" ] \vert{}\vert{} [[ "$DOMAIN" == *" "* ]]; then
    echo -e "${RED}Domain နာမည် မမှန်ကန်ပါ။${NC}"
    return
  fi

  local PORT=""
  local WEB_ROOT=""

  if [ "$mode" = "proxy" ]; then
    read -rp "Local Port (ဥပမာ 8000): " PORT </dev/tty
    if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] \vert{}\vert{} [ "$PORT" -gt 65535 ]; then
      echo -e "${RED}Port နံပါတ် မမှန်ကန်ပါ (1-65535)။${NC}"
      return
    fi
  else
    read -rp "Web Root [/var/www/$DOMAIN]: " WEB_ROOT </dev/tty
    WEB_ROOT="${WEB_ROOT:-/var/www/$DOMAIN}"
  fi

  read -rp "SSL Email (မထည့်ချင်ရင် Enter ကျော်ပါ): " EMAIL </dev/tty

  local CONF_PATH="/etc/nginx/sites-available/$DOMAIN"
  local ENABLED_PATH="/etc/nginx/sites-enabled/$DOMAIN"

  if [ -f "$CONF_PATH" ]; then
    read -rp "$DOMAIN config ရှိပြီးသားပါ။ အသစ်အစားထိုးမလား? (y/N): " OVERWRITE </dev/tty
    [[ ! "$OVERWRITE" =~ ^[Yy]$ ]] && return
  fi

  if [ "$mode" = "proxy" ]; then
    cat <<EOF > "$CONF_PATH"
server {
    listen 80;
    server_name $DOMAIN;
    client_max_body_size 100M;

    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
  else
    mkdir -p "$WEB_ROOT"
    [ ! -f "$WEB_ROOT/index.html" ] && echo "<h1>$DOMAIN is live</h1>" > "$WEB_ROOT/index.html"
    cat <<EOF > "$CONF_PATH"
server {
    listen 80;
    server_name $DOMAIN;
    root $WEB_ROOT;
    index index.html index.htm;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
  fi

  ln -sf "$CONF_PATH" "$ENABLED_PATH"

  if nginx -t; then
    systemctl reload nginx
    open_ufw_nginx
    issue_nginx_ssl "$DOMAIN" "$EMAIL"
  else
    echo -e "${RED}[!] Nginx config error ရှိနေပါတယ်။ Config ကို ပြန်ဖျက်လိုက်ပါပြီ။${NC}"
    rm -f "$ENABLED_PATH" "$CONF_PATH"
  fi
}

add_standalone_ssl() {
  ensure_certbot

  echo -e "\n${CYAN}--- Standalone SSL (PasarGuard / Xray — No Nginx) ---${NC}"
  read -rp "Domain (ဥပမာ sub.example.com): " DOMAIN </dev/tty
  DOMAIN=$(echo "$DOMAIN" | xargs)
  if [ -z "$DOMAIN" ] \vert{}\vert{} [[ "$DOMAIN" == *" "* ]]; then
    echo -e "${RED}Domain နာမည် မမှန်ကန်ပါ။${NC}"
    return
  fi

  read -rp "SSL Email (မထည့်ချင်ရင် Enter ကျော်ပါ): " EMAIL </dev/tty

  # Check Port 80 availability
  local nginx_stopped=0
  if systemctl is-active --quiet nginx 2>/dev/null; then
    echo -e "${YELLOW}[!] Nginx က Port 80 ကို သုံးနေပါတယ်။${NC}"
    read -rp "SSL ထုတ်နေတုန်း Nginx ကို ခဏရပ်ပြီး ပြီးမှပြန်ဖွင့်မလား? (Y/n): " STOP_NGINX </dev/tty
    if [[ ! "$STOP_NGINX" =~ ^[Nn]$ ]]; then
      systemctl stop nginx
      nginx_stopped=1
    else
      echo -e "${RED}Port 80 မလွတ်ဘဲ Standalone SSL ထုတ်လို့မရပါ။${NC}"
      return
    fi
  elif ss -tln 2>/dev/null | awk '{print $4}' \vert{} grep -qE '(:\vert{}\.)80$'; then
    echo -e "${RED}[!] တခြား service တစ်ခုက Port 80 ကို သုံးနေပါတယ်။ အရင်ရပ်ပြီးမှ ပြန်စမ်းပါ:${NC}"
    ss -tlnp 2>/dev/null | grep -E '(:|\.)80\b' || true
    return
  fi

  open_ufw_port80

  echo -e "${CYAN}[*]$DOMAIN အတွက် Standalone SSL ထုတ်နေပါတယ်...${NC}"
  local status=0
  if [ -n "$EMAIL" ]; then
    certbot certonly --standalone -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" \vert{}\vert{} status=$?
  else
    certbot certonly --standalone -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email \vert{}\vert{} status=$?
  fi

  if [ "$nginx_stopped" -eq 1 ]; then
    systemctl start nginx
  fi

  if [ "$status" -ne 0 ]; then
    echo -e "${RED}[!] SSL ထုတ်တာ မအောင်မြင်ပါ။ DNS A Record, Port 80 နဲ့ Cloudflare Proxy (Grey Cloud) ကို ပြန်စစ်ပါ။${NC}"
    return
  fi

  local LIVE_CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  local LIVE_KEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"

  echo -e "\n${GREEN}[✓] Standalone SSL အောင်မြင်စွာ ထုတ်ပြီးပါပြီ!${NC}"
  echo -e "${CYAN}--- Standard Cert Paths (Xray / Direct) ---${NC}"
  echo -e "  Fullchain (Cert): ${GREEN}$LIVE_CERT${NC}"
  echo -e "  Private Key:      ${GREEN}$LIVE_KEY${NC}"

  echo ""
  read -rp "PasarGuard Docker (/var/lib/pasarguard/certs/$DOMAIN/) ထဲ copy ကူးပြီး auto-renew hook ပါ ချိတ်မလား? (y/N): " COPY_PG </dev/tty
  if [[ "$COPY_PG" =~ ^[Yy]$ ]]; then
    local PG_DIR="/var/lib/pasarguard/certs/$DOMAIN"
    local HOOK_DIR="/etc/letsencrypt/renewal-hooks/deploy"
    local HOOK_PATH="$HOOK_DIR/pasarguard-${DOMAIN}.sh"

    mkdir -p "$PG_DIR" "$HOOK_DIR"
    cp -L "$LIVE_CERT" "$PG_DIR/fullchain.pem"
    cp -L "$LIVE_KEY" "$PG_DIR/privkey.pem"
    chmod 644 "$PG_DIR/fullchain.pem"
    chmod 600 "$PG_DIR/privkey.pem"

    cat <<EOF > "$HOOK_PATH"
#!/usr/bin/env bash
if [ -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]; then
  mkdir -p "$PG_DIR"
  cp -L "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" "$PG_DIR/fullchain.pem"
  cp -L "/etc/letsencrypt/live/$DOMAIN/privkey.pem" "$PG_DIR/privkey.pem"
  chmod 644 "$PG_DIR/fullchain.pem"
  chmod 600 "$PG_DIR/privkey.pem"
fi
EOF
    chmod +x "$HOOK_PATH"

    echo -e "\n${GREEN}[✓] PasarGuard folder ထဲ copy ကူးပြီး auto-renew hook ချိတ်ပြီးပါပြီ။${NC}"
    echo -e "${CYAN}--- /opt/pasarguard/.env ထဲ Copy-Paste ထည့်ရန် ---${NC}"
    echo "UVICORN_SSL_CERTFILE=\"$PG_DIR/fullchain.pem\""
    echo "UVICORN_SSL_KEYFILE=\"$PG_DIR/privkey.pem\""
  fi
}

list_domains() {
  echo -e "\n${CYAN}--- Active Nginx Sites ---${NC}"
  local found=0
  if [ -d /etc/nginx/sites-enabled ]; then
    for f in /etc/nginx/sites-enabled/*; do
      [ -e "$f" ] || continue
      local name
      name=$(basename "$f")
      [ "$name" = "default" ] && continue
      echo -e "  • ${GREEN}$name${NC}"
      found=1
    done
  fi
  [ "$found" -eq 0 ] && echo "  (Nginx Site မရှိသေးပါ)"

  echo -e "\n${CYAN}--- SSL Certificates & Paths ---${NC}"
  if command -v certbot >/dev/null 2>&1; then
    certbot certificates 2>/dev/null | grep -E "Certificate Name:|Domains:|Expiry Date:|Certificate Path:|Private Key Path:" || echo "  (SSL Certificate မရှိသေးပါ)"
  else
    echo "  (Certbot မသွင်းရသေးပါ)"
  fi
}

delete_domain() {
  declare -A seen
  local domains=()

  if [ -d /etc/nginx/sites-available ]; then
    for f in /etc/nginx/sites-available/*; do
      [ -e "$f" ] || continue
      local name
      name=$(basename "$f")
      [ "$name" = "default" ] && continue
      if [ -z "${seen[$name]}" ]; then
        seen[$name]=1
        domains+=("$name")
      fi
    done
  fi

  if [ -d /etc/letsencrypt/live ]; then
    for d in /etc/letsencrypt/live/*; do
      [ -d "$d" ] || continue
      local name
      name=$(basename "$d")
      if [ -z "${seen[$name]}" ]; then
        seen[$name]=1
        domains+=("$name")
      fi
    done
  fi

  if [ "${#domains[@]}" -eq 0 ]; then
    echo -e "\n${YELLOW}ဖျက်စရာ Domain / SSL Certificate မရှိပါ။${NC}"
    return
  fi

  echo -e "\n${CYAN}ဖျက်မယ့် Domain / Certificate နံပါတ်ကို ရွေးပါ:${NC}"
  local i=1
  for d in "${domains[@]}"; do
    local tag=""
    [ -f "/etc/nginx/sites-available/$d" ] && tag+="Nginx "
    [ -d "/etc/letsencrypt/live/$d" ] && tag+="SSL"
    echo "  $i) $d  [${tag% }]"
    ((i++))
  done
  echo "  0) ပယ်ဖျက်မယ် (Cancel)"

  read -rp "ရွေးချယ်မှု: " CHOICE </dev/tty
  if ! [[ "$CHOICE" =~ ^[0-9]+$ ]] \vert{}\vert{} [ "$CHOICE" -eq 0 ] || [ "$CHOICE" -gt "${#domains[@]}" ]; then
    return
  fi

  local TARGET="${domains[$((CHOICE-1))]}"
  read -rp "$TARGET ကို အတည်ဖျက်မှာ သေချာလား? (y/N): " CONFIRM </dev/tty
  [[ ! "$CONFIRM" =~ ^[Yy]$ ]] && return

  if [ -f "/etc/nginx/sites-available/$TARGET" ] \vert{}\vert{} [ -L "/etc/nginx/sites-enabled/$TARGET" ]; then
    rm -f "/etc/nginx/sites-enabled/$TARGET" "/etc/nginx/sites-available/$TARGET"
    if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
      systemctl is-active --quiet nginx && systemctl reload nginx
      echo -e "${GREEN}[✓] Nginx config ဖျက်ပြီးပါပြီ။${NC}"
    else
      echo -e "${YELLOW}[!] Nginx config ဖျက်ပြီးပါပြီ (nginx -t ပြန်စစ်ပါ)။${NC}"
    fi
  fi

