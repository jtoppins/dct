MAKEFLAGS := --no-print-directory

PHONY := __all
__all:

unexport LC_ALL
unexport GREP_OPTIONS

this-makefile := $(lastword $(MAKEFILE_LIST))
srctree := $(realpath $(dir $(this-makefile)))

# Beautify output
# ----------------------------------------------------------------
# Build commands start with "cmd_". You can optionally define
# "quiet_cmd_*". If defined, the short log is printed. Otherwise,
# no log from that command is printed by default.
#
# e.g.)
#    quiet_cmd_install = INSTALL  $(SOURCE)
#          cmd_install = $(INSTALL) $(SOURCE) $(DEST)
#
# A simple variant is to prefix commands with $(Q) - that's useful
# for commands that shall be hidden in non-verbose mode.
#
#    $(Q)$(INSTALL) foo
#
# If BUILD_VERBOSE contains 1, the whole command is echoed.
# Use 'make V=1' to see the full commands

ifeq ("$(origin V)", "command line")
	BUILD_VERBOSE = $(V)
endif

quiet = quiet_
Q = @

ifneq ($(findstring 1, $(BUILD_VERBOSE)),)
	quiet =
	Q =
endif

# If the user is running make -s (silent mode), suppress echoing of
# commands
ifneq ($(findstring s,$(firstword -$(MAKEFLAGS))),)
quiet=silent_
override BUILD_VERBOSE :=
endif

export quiet Q BUILD_VERBOSE

cmd = $(if $(Q),@set -e; echo "$(quiet_cmd_$(1))"; $(cmd_$(1)),$(cmd_$(1)))
chkprefix = $(if $(REALPREFIX),$(call cmd,$(1)),$(error PREFIX not defined.))

# prefix is used to change the install target
REALPREFIX = $(if $(PREFIX), "$(PREFIX)"/,)
MODNAME       := dct
PROJ_VERSION  ?= $(shell git describe 2>/dev/null || echo "0.0")

# The double ';;' at the end of this line is required
LUA_PATH := $(CURDIR)/src/?.lua;$(CURDIR)/scripts/?.lua;;
export LUA_PATH

# Make variables
INSTALL               = install
INSTALLFLAGS          = --compare
ZIP                   = zip
UNZIP                 = unzip
ZIP_OPTS              = $(if $(Q),-q)
TAR                   = tar
SED                   = sed
LUA                   = lua5.1
LUACC                 = luac
LUACHECK              = luacheck
LUACHECK_OPTS         = $(if $(Q),-q)
LUATESTS              = busted
LUADOC                = ldoc
LUADOC_OPTS           = $(if $(Q),-q) -i
TZ                    = "UTC 0"
WGET                  = wget
WGET_OPTS             = $(if $(Q),-q)
GREP                  = grep
GREP_OPTS             = $(if $(Q),-q)
DISTPREFIX           := .build
SCRIPTS_INSTALL_PATH  = $(REALPREFIX)Scripts
CONFIGS_INSTALL_PATH  = $(REALPREFIX)Config
DCSEXT_VERSION       := v14.1
DCSEXT_ZIP           := dcsext-$(DCSEXT_VERSION).zip
DCSEXT_URL           := https://github.com/jtoppins/lua-libs/releases/download/$(DCSEXT_VERSION)/$(DCSEXT_ZIP)
DCSEXT_DIR           := lua-libs-$(DCSEXT_VERSION)
READ_GLOBALS := net|atmosphere|country|env|Unit|Object|StaticObject|Group|coalition|world|timer|trigger|missionCommands|coord|land|SceneryObject|AI|Controller|radio|Weapon|Airbase|VoiceChat|Disposition|Spot|Warehouse

export PREFIX PROJ_VERSION
export INSTALL INSTALLFLAGS ZIP TAR SED LUA LUACC LUACHECK LUATESTS TZ
export LUACHECK_OPTS LUADOC LUADOC_OPTS

generated_docs := docs/_reference
generated_sources := src/$(MODNAME).lua
source_files := $(generated_sources)
source_files += $(filter %.lua, $(shell find src -type f -name '*.lua'))
rm-files := $(generated_docs) $(generated_sources)
install-targets := install_mod install_dcsext

PHONY += all
__all: all

PHONY += all
all: generated

PHONY += generated generated-docs
generated: $(generated_sources)
generated-docs: $(generated_docs)

PHONY += install install_mod install_dcsext
install_mod: generated
	$(call chkprefix,install_mod)

install_dcsext: $(DCSEXT_ZIP)

$(DCSEXT_ZIP):
	$(call chkprefix,install_dcsext)

install: $(install-targets)

PHONY += uninstall
uninstall:
	$(call chkprefix,remove_mod)

PHONY += dist
dist: $(MODNAME)-$(PROJ_VERSION).zip

$(MODNAME)-$(PROJ_VERSION).zip: PREFIX=$(DISTPREFIX)
$(MODNAME)-$(PROJ_VERSION).zip: install
	$(call cmd,distzip)

PHONY += check syntax tests shadowed
check: syntax tests generated-docs shadowed

shadowed:
	$(call cmd,shadowed)

syntax: generated
	$(Q)$(LUACHECK) $(LUACHECK_OPTS) src tests scripts/gendocs
	$(Q)git diff --check

tests: REALPREFIX=$(srctree)/tests/extern
tests: generated install_dcsext
	$(Q)(cd tests; $(LUATESTS))

PHONY += bench bench-full
bench: REALPREFIX=$(srctree)/tests/extern
bench: generated install_dcsext
	$(Q)(cd tests; $(LUATESTS) --run=$@)

bench-full: REALPREFIX=$(srctree)/tests/extern
bench-full: generated install_dcsext
	$(Q)(cd tests; $(LUATESTS) --run=$@)

PHONY += docs
docs: generated generated-docs

PHONY += clean distclean
distclean: clean
	$(Q)rm -rf $(DISTPREFIX)
	$(Q)rm -f *.zip
	$(Q)rm -rf tests/extern/Scripts/dcsext* \
		   tests/extern/Scripts/loadp*.lua \
		   tests/extern/Config/mission*

clean:
	$(call cmd,rmfiles)

PHONY += help
help:
	@echo 'Targets:'
	@echo '  clean        - Remove all built artifacts'
	@echo '  distclean    - Remove packaged artifacts'
	@echo '  check        - Run all unit tests and syntax checks'
	@echo '  shadowed     - Grep code base for locals shadowing DCS globals'
	@echo '  syntax       - Run luacheck lint checker'
	@echo '  tests        - Run unit tests'
	@echo '  bench        - Run pathfinding bench harness (quick mode)'
	@echo '  bench-full   - Run pathfinding bench harness (full mode)'
	@echo '  docs         - Build documentation'
	@echo '  install      - Install mod into the directory specified by'
	@echo '                 PREFIX'
	@echo '  uninstall    - Uninstall mod that was installed to PREFIX'
	@echo '  dist         - Build a releasable package, including docs'
	@echo ''
	@echo 'Variables:'
	@echo '  PREFIX       - the location where you want the mod installed'
	@echo ''
	@echo 'Example:'
	@echo '  make install PREFIX=/mnt/c/Users/userfoo/Saved\ Games/DCS'
	@echo ''
	@echo 'This will install mod into "userfoo" saved games folder'

quiet_cmd_shadowed = CHECK   shadowed read_globals
      cmd_shadowed = \
	if $(GREP) $(GREP_OPTS) -rnE --include='*.lua' \
		    '\<local[[:space:]]+([["alnum:]_]+[[:space:]]*,[[:space:]]*)*($(READ_GLOBALS))\>' $(srctree)/src; then exit 1; fi

quiet_cmd_distzip     = ZIP     $@
      cmd_distzip     = \
		(cd $(REALPREFIX); $(ZIP) $(ZIP_OPTS) -r .; mv zip.zip ../$@)

quiet_cmd_remove_mod  = RM      $(MODNAME)
      cmd_remove_mod  = \
		rm -rf $(SCRIPTS_INSTALL_PATH)/$(MODNAME)* \
			$(SCRIPTS_INSTALL_PATH)/loadplugins.lua

quiet_cmd_install_mod = INSTALL $(MODNAME) PREFIX=$(REALPREFIX)
      cmd_install_mod = \
		mkdir -p $(SCRIPTS_INSTALL_PATH); \
		cp -aL "$(srctree)"/src/* $(SCRIPTS_INSTALL_PATH); \
		find $(SCRIPTS_INSTALL_PATH) \( -name '*.lua.in' \) -type f \
			-exec rm -rf {} +; \
		find $(SCRIPTS_INSTALL_PATH) \( -name '.*.sw*' \) -type f \
			-exec rm -rf {} +

quiet_cmd_install_dcsext = INSTALL dcsext
      cmd_install_dcsext = \
		($(WGET) $(WGET_OPTS) $(DCSEXT_URL) > /dev/null; \
		cd $(REALPREFIX); \
		$(UNZIP) $(ZIP_OPTS) $(srctree)/$(DCSEXT_ZIP) > /dev/null;);

quiet_cmd_remove_dcsext = REMOVE dcsext
      cmd_remove_dcsext = \
		(cd $(REALPREFIX); \
		rm -rf Config Scripts/dcsext* Scripts/loadplugins.lua;)

quiet_cmd_rmfiles = CLEAN   $(rm-files)
      cmd_rmfiles = rm -rf $(rm-files)

quiet_cmd_genfile = GEN     $@
      cmd_genfile = \
		$(SED) -e "s:%VERSION%:$(PROJ_VERSION):" $< > $@

$(generated_sources): %.lua: %.lua.in
	$(call cmd,genfile)

quiet_cmd_gendocs = LDOC    $@
      cmd_gendocs = \
		mkdir -p $@; \
		$(LUADOC) $(LUADOC_OPTS) --filter pl.pretty.dump \
			src >$@/.refdump 2>$@/.refwarn; \
		test ! -s $@/.refwarn || \
			{ cat $@/.refwarn >&2; rm -rf $@; exit 1; }; \
		scripts/gendocs --output $@ - <$@/.refdump; \
		rm -f $@/.refdump $@/.refwarn

$(generated_docs): $(source_files) scripts/gendocs
	$(call cmd,gendocs)

.PHONY: $(PHONY)
