#!/usr/bin/env ruby
# Generate an isolated mihomo config for wan1 reachability probing.
# Usage: gen_probe_config.rb <source.yaml> <out.yaml> [mixed_port] [ctl_port] [dns_port]
require 'yaml'

src, out = ARGV[0], ARGV[1]
mixed = (ARGV[2] || 17899).to_i
ctl   = (ARGV[3] || 19090).to_i
dns   = (ARGV[4] || 17853).to_i

c = begin
  YAML.load_file(src, aliases: true)
rescue ArgumentError
  YAML.unsafe_load_file(src)
end
c['mixed-port'] = mixed
c['allow-lan'] = false
c['external-controller'] = "127.0.0.1:#{ctl}"
c['secret'] = ''
# Probing only needs the proxies; rules/groups would drag in GeoIP assets.
%w[port socks-port redir-port tproxy-port tun proxy-groups rule-providers
   sub-rules rules tunnels listeners ebpf routing-mark interface-name sniffer].each { |k| c.delete(k) }
c['mode'] = 'direct'

d = (c['dns'] ||= {})
d['enable'] = true
d['listen'] = "127.0.0.1:#{dns}"
d['enhanced-mode'] = 'normal'
d['nameserver'] = ['https://doh.pub/dns-query']
d['fallback'] = []
d['respect-rules'] = false
d['default-nameserver'] = ['223.5.5.5', '119.29.29.29', '114.114.114.114']
d.delete('nameserver-policy')
d.delete('fallback-filter')

iface = ARGV[5].to_s
(c['proxies'] || []).each do |p|
  if iface.empty?
    p.delete('interface-name')
  else
    p['interface-name'] = iface
  end
end

File.write(out, YAML.dump(c))
warn "probe config written: #{out}"
