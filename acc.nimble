# Package

version = "0.2.6"
author = "Jonas Schubert Erlandsson, Hannes Elvemyr"
description = "The Acc static site tools"
license = "GPL-3.0"
srcDir = "src"
bin = @["acc"]
paths = @[".","src"]


# Dependencies
#
# Everything acc imports, declared here and resolved by nimble. Versions are
# the ones acc is known to build and produce identical output with.

requires "nim >= 2.4.4"

requires "glob >= 0.11.3"        # step and blacklist globbing
requires "yaml >= 2.1.1"         # content loading
requires "docopt >= 0.7.1"       # CLI parsing
requires "ws >= 0.5.0"           # dev server live reload

# The @markdown module. This is the head of soasme/nim-markdown's pull request
# 78, which lets the package match with regex instead of std/re and so without
# pcre; src/nim.cfg selects that. Go back to the published package once it has
# the change. It uses regex's internal modules, hence the exact version.
requires "https://github.com/elcritch/nim-markdown#4fe0949ae060692f297a5f1e1949bfb710dd125c"
requires "regex == 0.27.0"

# Ours, tracked as git repositories rather than published packages. Checkouts
# that keep them as siblings compile against those working copies instead —
# see the paths in src/nim.cfg.

# The build context store.
requires "https://github.com/accelerate-ssg/arena.git#v0.1.2"

# The template engine: one bytecode VM with per-language frontends, backing
# both the @liquid and @mustache modules.
# Pinned past v0.4.1, which still matches with std/re and so needs pcre.
requires "https://github.com/accelerate-ssg/pitchfork.git#4a3ff1014fba17e7e393fdfa2d54fe778a98ef2c"
