#!/bin/sh
# NP_POLICY custom overwrite (installed by net_policy/scripts/npctl)
# Runs after OpenClash's own config edits; $1 = generated config path.
CONFIG_FILE="$1"
LOG_FILE="/tmp/openclash.log"
NP_NODES_FILE="${NP_NODES_FILE:-/etc/openclash/np_eth2_nodes.txt}"
[ -n "$CONFIG_FILE" ] && [ -f "$CONFIG_FILE" ] || exit 0

ruby -ryaml -E UTF-8 - "$CONFIG_FILE" "$NP_NODES_FILE" >>"$LOG_FILE" 2>&1 <<'RUBY'
cfg, list_path = ARGV[0], ARGV[1]

begin
  Value = begin
    YAML.load_file(cfg)
  rescue ArgumentError
    YAML.unsafe_load_file(cfg)
  end
rescue Exception => e
  warn "NP: load failed: #{e.class}: #{e.message}"
  exit 0
end
unless Value.is_a?(Hash)
  warn 'NP: config is not a mapping'
  exit 0
end

changed = []

# 1) DNS: domestic resolvers only. The client side stays on fake-ip; names
#    only need to resolve node endpoints and China domains.
d = (Value['dns'] ||= {})
d['enable'] = true
d['ipv6'] = false
d['nameserver'] = ['https://doh.pub/dns-query', 'https://dns.alidns.com/dns-query']
%w[nameserver-policy fallback fallback-filter].each { |k| d.delete(k) }
d['respect-rules'] = false
if !d['default-nameserver'].is_a?(Array) || d['default-nameserver'].empty?
  d['default-nameserver'] = ['223.5.5.5', '119.29.29.29', '114.114.114.114']
end
if !d['proxy-server-nameserver'].is_a?(Array) || d['proxy-server-nameserver'].empty?
  d['proxy-server-nameserver'] = ['223.5.5.5', '119.29.29.29', '114.114.114.114']
end

# 2) Per-node egress: nodes whose endpoint is unreachable over wan1 are
#    bound to the LTE interface, everything else keeps the wan1 default.
names = {}
begin
  if File.exist?(list_path)
    File.readlines(list_path, encoding: 'UTF-8').each do |line|
      n = line.strip
      names[n] = true unless n.empty?
    end
  end
rescue StandardError => e
  warn "NP: node list read failed: #{e.message}"
end

proxies = Value['proxies'].is_a?(Array) ? Value['proxies'] : []
proxies.each do |p|
  next unless p.is_a?(Hash) && p['name'].is_a?(String)
  if names[p['name']]
    p['interface-name'] = 'eth2'
  else
    p.delete('interface-name')
  end
end

groups = Value['proxy-groups'].is_a?(Array) ? Value['proxy-groups'] : []
by_name = {}
groups.each { |g| by_name[g['name']] = g if g.is_a?(Hash) && g['name'] }

# 3) keep ad/pseudo nodes out of selection and automatic groups
pseudo = /剩余流量|距离下次重置|套餐到期|官网|官方|超时|超\d+小时|看教程|测速改成|邀请好友|更新订阅|PASS-RULE/i
groups.each do |g|
  next unless g.is_a?(Hash) && g['proxies'].is_a?(Array)
  next unless %w[select url-test fallback load-balance].include?(g['type'].to_s)
  filtered = g['proxies'].reject { |n| n.is_a?(String) && n =~ pseudo }
  g['proxies'] = filtered unless filtered.empty?
end

# 4) 移联 line nodes stay selectable in auto groups (电信 line can be down)
mig = proxies.map { |p| p['name'] }.compact.select { |n| n.include?('移联') }
groups.each do |g|
  next unless g.is_a?(Hash) && g['proxies'].is_a?(Array)
  next unless %w[url-test fallback load-balance].include?(g['type'].to_s)
  mig.each { |n| g['proxies'] << n unless g['proxies'].include?(n) }
end

# 5) let Google Play GGC domains (xn--ngstr-lra8j.com) fall through to GEOIP,CN,DIRECT / MATCH
#    so mainland China GGC nodes (e.g. 114.250.x.x) go DIRECT instead of timing out via overseas proxies.
rules = Value['rules'].is_a?(Array) ? Value['rules'] : []
before_len = rules.size
rules.reject! { |r| r.is_a?(String) && r =~ /\ADOMAIN-SUFFIX\s*,\s*xn--ngstr-lra8j\.com\s*,/i }
changed << 'ggc-geoip' if rules.size != before_len

# 6) fail closed: the final rule must target a proxy group, never DIRECT
real = proxies.map { |p| p['name'] }.compact
idx = rules.rindex { |r| r.is_a?(String) && r =~ /\A(MATCH|FINAL)\s*,/ }
if idx
  target = rules[idx].split(',', 2)[1].to_s.strip
  unless by_name.key?(target) || real.include?(target)
    pick = groups.find { |g| g.is_a?(Hash) && g['type'] == 'select' && g['proxies'].is_a?(Array) &&
                            g['proxies'].any? { |n| by_name[n] && by_name[n]['type'] == 'url-test' } } ||
           groups.find { |g| g.is_a?(Hash) && g['type'] == 'select' && g['proxies'].is_a?(Array) } ||
           groups.find { |g| g.is_a?(Hash) && g['type'] == 'url-test' } ||
           groups.find { |g| g.is_a?(Hash) && g['type'] == 'fallback' }
    if pick
      rules[idx] = "MATCH,#{pick['name']}"
      target = pick['name']
      changed << 'match-target'
    end
  end
  unless rules.any? { |r| r.is_a?(String) && r =~ /\A(GEOIP|GEOSITE)\s*,\s*cn\s*,/i }
    rules.insert(idx, 'GEOIP,CN,DIRECT')
    changed << 'geoip-cn'
  end
  main = by_name[target]
  if main && main['type'] == 'select' && main['proxies'].is_a?(Array)
    ut = main['proxies'].find { |n| by_name[n] && by_name[n]['type'] == 'url-test' }
    unless ut
      main['proxies'].each do |n|
        g = by_name[n]
        next unless g && g['type'] == 'select' && g['proxies'].is_a?(Array)
        if g['proxies'].any? { |x| by_name[x] && by_name[x]['type'] == 'url-test' }
          ut = n
          break
        end
      end
    end
    if ut && main['proxies'].first != ut
      main['proxies'].delete(ut)
      main['proxies'].unshift(ut)
      changed << 'auto-default'
    end
  end
end
pick_name = (groups.find { |g| g.is_a?(Hash) && g['type'] == 'select' && g['proxies'].is_a?(Array) } || {})['name']
if pick_name
  rules.map! do |r|
    if r.is_a?(String) && r =~ /\A(MATCH|FINAL)\s*,\s*(DIRECT|REJECT)/i
      changed << 'direct-match'
      "MATCH,#{pick_name}"
    else
      r
    end
  end
end

File.write(cfg, YAML.dump(Value))
puts "NP overwrite: eth2=#{names.size} proxies=#{proxies.size} changes=#{changed.uniq.join(',')}"
RUBY

exit 0
