#!/usr/bin/env python3
"""Split the seven source views in a prepared resources tree (never the source tree)."""
import json
from pathlib import Path
import re
import sys

PAGES = ('overview', 'nodes', 'access', 'rules', 'advanced', 'updates', 'logs')
REQUIRE = re.compile(r"^'require ([^' ]+)(?: as [^']+)?';$", re.M)


def build(resources):
    source_resources = Path(__file__).resolve().parent.parent / 'htdocs/luci-static/resources'
    if resources.resolve() == source_resources:
        raise ValueError('copy resources to a prepared directory before generating pages')
    template = Path(__file__).with_name('page-entry.js').read_text()
    for name in PAGES:
        entry = resources / 'view/aether-proxy' / (name + '.js')
        source = entry.read_text()
        assert source.count("'require view';") == 1, entry
        assert source.count('return view.extend({') == 1, entry
        assert source.rstrip().endswith('});'), entry
        controller = source.replace("'require view';", "'require baseclass';").replace(
            'return view.extend({', 'return baseclass.extend({ page: {')
        controller = controller.rstrip()[:-3] + '} });\n'
        # LuCI modules export a class instance, but the page has no second view lifecycle.
        module = 'aether-proxy.' + name + '-page'
        target = resources / 'aether-proxy' / (name + '-page.js')
        assert not target.exists(), target
        # Preserve the source's parallel plugin wave and include any new transitive dependencies.
        modules = [module]

        def visit(text):
            for dependency in REQUIRE.findall(text):
                if not dependency.startswith('aether-proxy.') or dependency in modules:
                    continue
                modules.append(dependency)
                visit((resources / (dependency.replace('.', '/') + '.js')).read_text())

        visit(source)
        target.write_text(controller)
        requests = ',\n\t\t\t'.join('L.require(' + json.dumps(m) + ')' for m in modules)
        entry.write_text(template.replace('/* @MODULES@ */', requests))


if __name__ == '__main__':
    build(Path(sys.argv[1]))
