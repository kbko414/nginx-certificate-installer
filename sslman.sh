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

ensure_deps() {
  if ! command -v nginx >/dev/null 2>&1 || ! command -v certbot >/dev/null 2>&1; then
    echo -e "${YELLOW}Nginx နဲ့ Certbot ကို install လုပ်နေပါတယ်...${NC}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx certbot python3-certbot-nginx
    systemctl enable --now nginx >/dev/null 2>&1
  fi
}

open_ufw() {
  if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
    ufw allow 'Nginx Full' >/dev/null 2>&1
  fi
}

issue_ssl() {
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
  ensure_deps

  echo ""
  read -rp "Domain (ဥပမာ app.example.com): " DOMAIN </dev/tty
  DOMAIN=$(echo "$DOMAIN" | xargs)
  if [ -z "$DOMAIN" ] || [[ "$DOMAIN" == *" "* ]]; then
    echo -e "${RED}Domain နာမည် မမှန်ကန်ပါ။${NC}"
    return
  fi

  local PORT=""
  local WEB_ROOT=""

  if [ "$mode" = "proxy" ]; then
    read -rp "Local Port (ဥပမာ 8000): " PORT </dev/tty
    if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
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
    cat <<EOF> "$CONF_PATH"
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
    cat <<EOF> "$CONF_PATH"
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
    open_ufw
    issue_ssl "$DOMAIN" "$EMAIL"
  else
    echo -e "${RED}[!] Nginx config error ရှိနေပါတယ်။ Config ကို ပြန်ဖျက်လိုက်ပါပြီ။${NC}"
    rm -f "$ENABLED_PATH" "$CONF_PATH"
  fi
}

list_domains() {
  echo -e "\n${CYAN}--- Active Nginx Sites ---${NC}"
  local found=0
  for f in /etc/nginx/sites-enabled/*; do
    [ -e "$f" ] || continue
    local name
    name=$(basename "$f")
    [ "$name" = "default" ] && continue
    echo -e "  • ${GREEN}$name${NC}"
    found=1
  done
  [ "$found" -eq 0 ] && echo "  (Domain မရှိသေးပါ)"

  echo -e "\n${CYAN}--- SSL Certificates ---${NC}"
  if command -v certbot >/dev/null 2>&1; then
    certbot certificates 2>/dev/null | grep -E "Certificate Name:|Domains:|Expiry Date:" || echo "  (SSL Certificate မရှိသေးပါ)"
  else
    echo "  (Certbot မသွင်းရသေးပါ)"
  fi
}

delete_domain() {
  local domains=()
  for f in /etc/nginx/sites-available/*; do
    [ -e "$f" ] || continue
    local name
    name=$(basename "$f")
    [ "$name" = "default" ] && continue
    domains+=("$name")
  done

  if [ "${#domains[@]}" -eq 0 ]; then
    echo -e "\n${YELLOW}ဖျက်စရာ Domain မရှိပါ။${NC}"
    return
  fi

  echo -e "\n${CYAN}ဖျက်မယ့် Domain နံပါတ်ကို ရွေးပါ:${NC}"
  local i=1
  for d in "${domains[@]}"; do
    echo "  $i) $d"
    ((i++))
  done
  echo "  0) ပယ်ဖျက်မယ် (Cancel)"

  read -rp "ရွေးချယ်မှု: " CHOICE </dev/tty
  if ! [[ "$CHOICE" =~ ^[0-9]+$ ]] || [ "$CHOICE" -eq 0 ] || [ "$CHOICE" -gt "${#domains[@]}" ]; then
    return
  fi

  local TARGET="${domains[$((CHOICE-1))]}"
  read -rp "$TARGET ကို အတည်ဖျက်မှာ သေချာလား? (y/N): " CONFIRM </dev/tty
  [[ ! "$CONFIRM" =~ ^[Yy]$ ]] && return

  rm -f "/etc/nginx/sites-enabled/$TARGET" "/etc/nginx/sites-available/$TARGET"
  if nginx -t >/dev/null 2>&1; then
    systemctl reload nginx
    echo -e "${GREEN}[✓] Nginx config ဖျက်ပြီးပါပြီ။${NC}"
  else
    echo -e "${RED}[!] Nginx config test မအောင်မြင်ပါ — nginx -t နဲ့ ပြန်စစ်ပါ။${NC}"
  fi

  if [ -d "/etc/letsencrypt/live/$TARGET" ]; then
    read -rp "$TARGET ရဲ့ SSL Certificate ပါ ဖျက်မလား? (y/N): " DEL_SSL </dev/tty
    if [[ "$DEL_SSL" =~ ^[Yy]$ ]]; then
      certbot delete --cert-name "$TARGET" --non-interactive
      echo -e "${GREEN}[✓] SSL Certificate ဖျက်ပြီးပါပြီ။${NC}"
    fi
  fi

  if [ -d "/var/www/$TARGET" ]; then
    read -rp "/var/www/$TARGET folder ပါ ဖျက်မလား? (y/N): " DEL_WEB </dev/tty
    if [[ "$DEL_WEB" =~ ^[Yy]$ ]]; then
      rm -rf "/var/www/$TARGET"
      echo -e "${GREEN}[✓] Web folder ဖျက်ပြီးပါပြီ။${NC}"
    fi
  fi
}

ssl_renew_menu() {
  ensure_deps
  echo -e "\n${CYAN}--- SSL Renew & Status ---${NC}"
  echo -n "Auto-Renew Timer: "
  if systemctl is-active --quiet certbot.timer 2>/dev/null; then
    echo -e "${GREEN}Active (Auto-Renew အလုပ်လုပ်နေပါတယ်)${NC}"
  else
    echo -e "${YELLOW}Inactive (Cron သို့မဟုတ် Manual စစ်ရန်လို)${NC}"
  fi

  echo ""
  echo "  1) Auto-Renew စမ်းသပ်မယ် (Dry-Run)"
  echo "  2) SSL အားလုံး Renew လုပ်မယ်"
  echo "  3) Certificate အသေးစိတ် ကြည့်မယ်"
  echo "  0) နောက်ပြန်သွားမယ်"
  read -rp "ရွေးချယ်မှု: " SUB </dev/tty

  case "$SUB" in
    1) certbot renew --dry-run ;;
    2) certbot renew && systemctl reload nginx ;;
    3) certbot certificates ;;
    *) return ;;
  esac
}

nginx_status() {
  echo -e "\n${CYAN}--- Nginx Test & Reload ---${NC}"
  if nginx -t; then
    systemctl reload nginx
    echo -e "${GREEN}[✓] Nginx config မှန်ကန်ပြီး reload လုပ်ပြီးပါပြီ။${NC}"
  fi
}

while true; do
  clear 2>/dev/null || true
  echo -e "${CYAN}==============================${NC}"
  echo -e "${CYAN}   Nginx + SSL Manager Menu   ${NC}"
  echo -e "${CYAN}==============================${NC}"
  echo "  1) Add Domain (Reverse Proxy)"
  echo "  2) Add Domain (Static Site)"
  echo "  3) List Domains & SSL Status"
  echo "  4) Check / Renew SSL"
  echo "  5) Delete Domain & SSL"
  echo "  6) Test & Reload Nginx"
  echo "  0) Exit"
  echo -e "${CYAN}------------------------------${NC}"
  read -rp "ရွေးချယ်ပါ [0-6]: " OPT </dev/tty

  case "$OPT" in
    1) add_domain "proxy"; pause ;;
    2) add_domain "static"; pause ;;
    3) list_domains; pause ;;
    4) ssl_renew_menu; pause ;;
    5) delete_domain; pause ;;
    6) nginx_status; pause ;;
    0) echo "Bye!"; exit 0 ;;
    *) echo -e "${RED}0 ကနေ 6 အတွင်း ရွေးပေးပါ။${NC}"; sleep 1 ;;
  esac
done
