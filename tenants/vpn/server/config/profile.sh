set -eu

cat > /run/portal/${tenant_name}.ovpn <<EOF
client
dev tun
proto udp
remote ${tenant_name}-vpn.${domain_wahoo_li:=wahoo.li} ${tenant_vpn_port}
resolv-retry infinite
nobind
remote-cert-tls server
verify-x509-name ${tenant_name}-vpn.${domain_wahoo_li:=wahoo.li} name
setenv CLIENT_CERT 0
explicit-exit-notify
<auth-user-pass>
${tenant_name}
sso
</auth-user-pass>
<ca>
$(cat /etc/openvpn/pki/ca.crt)
</ca>
<tls-crypt>
$(cat /etc/openvpn/keys/tls-crypt.key)
</tls-crypt>
EOF
