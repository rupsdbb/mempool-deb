#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Write the nginx site template of the mempool-frontend package from mempool's own nginx files.

    nginx-site.py <nginx.conf> <nginx-mempool.conf> <web-root> <comment>

nginx-mempool.conf is upstream's server configuration (the body of a server block);
nginx.conf holds, at http level, the "map" blocks it relies on ($lang from the language
cookie or Accept-Language). The site gets those maps that the server uses, directly or
through another map, and the server with this package's web root. mempool-nginx renders the site from this template:
%LISTEN%, %SERVER_NAME%, %TLS% (certificate, HSTS) and %REDIRECT% (an HTTP server that
redirects to HTTPS) come from /etc/mempool/nginx.env.
"""
import re
import sys

conf_path, server_path, root, comment = sys.argv[1:5]
conf = open(conf_path).read()
server = open(server_path).read()

# map <source> <$output> { ... }  (no nested braces inside a map)
maps = {}
order = []
for m in re.finditer(r"^[ \t]*map[ \t]+(\S+)[ \t]+\$(\w+)[ \t]*\{.*?^[ \t]*\}[ \t]*$", conf, re.M | re.S):
    maps[m.group(2)] = (m.group(1), m.group(0))
    order.append(m.group(2))
used = set(re.findall(r"\$(\w+)", server))
keep = set()
changed = True
while changed:
    changed = False
    for name in order:
        if name in keep or name not in used:
            continue
        keep.add(name)
        used.update(re.findall(r"\$(\w+)", maps[name][1]))
        changed = True
if "lang" not in keep:
    sys.exit("nginx-mempool.conf no longer uses $lang from nginx.conf's maps; review lib/nginx-site.py")

old_root = re.compile(r"^([ \t]*root[ \t]+)/var/www/mempool/browser;", re.M)
if not old_root.search(server):
    sys.exit("nginx-mempool.conf has no 'root /var/www/mempool/browser;' to replace")
server = old_root.sub(lambda m: m.group(1) + root + ";", server)

# Upstream passes a few paths (/api/v1/services) to mempool.space. nginx resolves such a host
# name when it starts: at boot, before DNS works, that fails and stops nginx with all its
# sites. A self-hosted instance must not send its visitors' requests to mempool.space
# anyway: those locations answer 404 instead.
local = re.compile(r"https?://(127\.0\.0\.1|localhost|\[::1\])([:/;]|$)")
def no_remote(m):
    if local.match(m.group(2)):
        return m.group(0)
    print(f"nginx-site.py: {m.group(2)} replaced by 'return 404'", file=sys.stderr)
    return f"{m.group(1)}return 404;  # was: proxy_pass {m.group(2)}"
server = re.sub(r"^([ \t]*)proxy_pass[ \t]+([^;\s]+);[^\n]*$", no_remote, server, flags=re.M)
if re.search(r"\b(resolver|upstream)\b", server):
    sys.exit("nginx-mempool.conf now uses resolver/upstream blocks; review lib/nginx-site.py")

out = [f"# {line}".rstrip() for line in comment.splitlines()]
out.append("")
for name in order:
    if name in keep:
        block = maps[name][1].splitlines()
        indent = re.match(r"[ \t]*", block[0]).group(0)
        out += [l[len(indent):] if l.startswith(indent) else l.lstrip() for l in block]
        out.append("")
if re.search(r"%[A-Z_]+%", server):
    sys.exit("nginx-mempool.conf contains a %NAME% placeholder of the template; review lib/nginx-site.py")
out += ["server {", "%LISTEN%", "\tserver_name %SERVER_NAME%;", "%TLS%", ""]
out += [l.rstrip() for l in server.rstrip("\n").splitlines()]
out += ["}", "%REDIRECT%"]
sys.stdout.write("\n".join(out) + "\n")
