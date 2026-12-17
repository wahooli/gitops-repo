set -eu

cat > /run/portal/box.ovpn <<EOF
client
dev tun
proto udp
remote box-vpn.${domain_wahoo_li:=wahoo.li} 1194
resolv-retry infinite
nobind
remote-cert-tls server
verify-x509-name box-vpn.${domain_wahoo_li:=wahoo.li} name
setenv CLIENT_CERT 0
explicit-exit-notify
<auth-user-pass>
box
sso
</auth-user-pass>
<ca>
$(cat /etc/openvpn/pki/ca.crt)
</ca>
<tls-crypt>
$(cat /etc/openvpn/keys/tls-crypt.key)
</tls-crypt>
EOF
