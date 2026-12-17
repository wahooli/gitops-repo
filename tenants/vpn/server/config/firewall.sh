set -eu

iptables -F INPUT
iptables -F FORWARD
iptables -P FORWARD DROP
iptables -A INPUT -i tun+ -d ${tenant_vpn_net}.1 -p udp --dport 53 -j ACCEPT
iptables -A INPUT -i tun+ -d ${tenant_vpn_net}.1 -p tcp --dport 53 -j ACCEPT
iptables -A INPUT -i tun+ -d ${tenant_vpn_net}.1 -p tcp --dport 80 -j ACCEPT
iptables -A INPUT -i tun+ -d ${tenant_vpn_net}.1 -p tcp --dport 443 -j ACCEPT
iptables -A INPUT -i tun+ -d ${tenant_vpn_net}.1 -p icmp --icmp-type echo-request -j ACCEPT
iptables -A INPUT -i tun+ -j DROP
