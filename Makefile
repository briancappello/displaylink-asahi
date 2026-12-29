#
# Versions
#

DAEMON_VERSION := 6.4.0-22
VERSION        := 1.15.1
RELEASE        := 6

#
# Dependencies
#

ARCH := $(shell uname -m)
DAEMON_PKG := DisplayLink_USB_Graphics_Software_for_Ubuntu_$(DAEMON_VERSION).zip
EVDI_PKG   := v$(VERSION).tar.gz
SPEC_FILE  := displaylink.spec

# The following is a little clunky, but we need to ensure the resulting
# tarball expands the same way as the upstream tarball
EVDI_MAIN_BRANCH   := main
EVDI_MAIN_REPO     := https://github.com/DisplayLink/evdi.git
EVDI_MAIN_BASE_DIR := /var/tmp
EVDI_MAIN          := $(EVDI_MAIN_BASE_DIR)/evdi-$(VERSION)

PATCH_DEPS := evdi-cpu-optimizations.patch evdi-linux-7.4-compat.patch displaylink-driver.service displaylink-sleep-extractor.sh displaylink-udev-extractor.sh displaylink-udev-script.patch
BUILD_DEPS := $(DAEMON_PKG) $(SPEC_FILE) $(PATCH_DEPS)
BUILD_DEPS_GITHUB_EVDI := $(DAEMON_PKG) $(EVDI_PKG) $(SPEC_FILE) $(PATCH_DEPS)
HAS_DNF := $(shell command -v dnf >/dev/null 2>&1 && echo 1 || echo 0)

#
# Targets
#

RPM := $(ARCH)/displaylink-$(VERSION)-$(RELEASE).$(ARCH).rpm
SRPM       := displaylink-$(VERSION)-$(RELEASE).src.rpm

TARGETS    := $(RPM) $(SRPM)

# Use release found on GitHub instead of what comes in the
# Displaylink download
RPM_GITHUB_EVDI  := $(ARCH)/displaylink-$(VERSION)-$(RELEASE).github_evdi.$(ARCH).rpm
SRPM_GITHUB_EVDI := displaylink-$(VERSION)-$(RELEASE).github_evdi.src.rpm

TARGETS_GITHUB_EVDI := $(RPM_GITHUB_EVDI) $(SRPM_GITHUB_EVDI)

#
# Upstream checks
#

EVDI_GITHUB := https://api.github.com/repos/DisplayLink/evdi

define get_latest_prerelease
	curl -s $(EVDI_GITHUB)/releases?per_page=1 \
		-H "Accept: application/vnd.github.full+json" |\
		grep tag_name | sed s/[^0-9\.]//g
endef

define get_release_version
        echo -e "$(RELEASE)" | tr -d '[:space:]'
endef

define get_main_date
	curl -s $(EVDI_GITHUB)/branches/main \
		-H "Accept: application/vnd.github.full+json" |\
		grep date | head -1 | cut -d: -f 2- |\
		sed s/[^0-9TZ]//g
endef

#
# PHONY targets
#

.PHONY: all github rpm srpm rpm-github srpm-github devel main rawhide clean clean-rawhide clean-mainline clean-all versions install

all: $(TARGETS)

# Use evdi tagged release on Github instead of using what is bundled in Displaylink download
github-release: $(TARGETS_GITHUB_EVDI)

rpm: $(RPM)

srpm: $(RPM)

rpm-github: $(RPM_GITHUB_EVDI)

srpm-github: $(SRPM_GITHUB_EVDI)

ifeq ($(HAS_DNF),1)
install: rpm-github
	sudo dnf install $(RPM_GITHUB_EVDI)
else
install:
	sudo ./scripts/apply-evdi-dkms-patch.sh
endif

# Pull latest code from main branch
devel: main
main: $(EVDI_MAIN)
	cd $(EVDI_MAIN) && git pull
	tar -z -c -f $(EVDI_PKG) -C $(EVDI_MAIN_BASE_DIR) evdi-$(VERSION)

# Change release version for running on Fedora Rawhide
rawhide:
	@echo Checking last upstream commit date...
	$(MAKE) RELEASE="`$(get_release_version)`.rawhide.`$(get_main_date)`" main github-release EXTRA_DEFINES="--define '_rawhide 1'"

clean-rawhide:
	@echo Checking last upstream commit date...
	$(MAKE) RELEASE="`$(get_release_version)`.rawhide.`$(get_main_date)`" clean-mainline

clean-mainline:
	rm -rf $(TARGETS) $(EVDI_MAIN) $(EVDI_PKG)

clean: clean-mainline clean-rawhide

clean-all:
	rm -rf $(ARCH)/*.rpm displaylink*.src.rpm $(EVDI_PKG) $(EVDI_MAIN)

# for testing our version construction
versions:
	@echo VERSION: $(VERSION)
	@echo Checking upstream version...
	@version=`$(get_latest_prerelease)` && echo UPSTREAM: $$version
	@echo Checking upstream version...done
	@echo
	@echo Checking last upstream commit date...
	@main_date=`$(get_main_date)` && echo MAIN_DATE: $$main_date
	@echo Checking last upstream commit date...done

#
# Real targets
#

$(EVDI_MAIN):
	git clone --depth 1 -b $(EVDI_MAIN_BRANCH) $(EVDI_MAIN_REPO) $(EVDI_MAIN)

define fetch_source
	@set -e; \
	for attempt in 1 2 3 4 5; do \
		rm -f "$@.tmp"; \
		if command -v curl >/dev/null 2>&1; then \
			curl -fsSL --connect-timeout 30 --max-time 180 -o "$@.tmp" "$(1)" || true; \
		else \
			wget --no-verbose --timeout=30 --tries=1 -O "$@.tmp" "$(1)" || true; \
		fi; \
		if [ -s "$@.tmp" ]; then \
			if grep -qF "($@)" sources 2>/dev/null; then \
				if grep -F "($@)" sources | sed "s|($@)|($@.tmp)|" | sha512sum -c --status -; then \
					mv "$@.tmp" "$@"; \
					exit 0; \
				fi; \
				echo "Checksum mismatch for $@ (attempt $$attempt/5), retrying..." >&2; \
			else \
				mv "$@.tmp" "$@"; \
				exit 0; \
			fi; \
		else \
			echo "Download failed or empty for $@ (attempt $$attempt/5), retrying..." >&2; \
		fi; \
		sleep 5; \
	done; \
	rm -f "$@.tmp"; \
	echo "ERROR: Failed to download $@ after 5 attempts" >&2; \
	exit 1
endef

$(DAEMON_PKG):
	$(call fetch_source,https://www.synaptics.com/sites/default/files/exe_files/2026-10/DisplayLink%20USB%20Graphics%20Software%20for%20Ubuntu6.4-EXE.zip)
$(EVDI_PKG):
	$(call fetch_source,https://github.com/DisplayLink/evdi/archive/v$(VERSION).tar.gz)

BUILD_DEFINES =                                                     \
    --define "_topdir `pwd`"                                        \
    --define "_sourcedir `pwd`"                                     \
    --define "_rpmdir `pwd`"                                        \
    --define "_specdir `pwd`"                                       \
    --define "_srcrpmdir `pwd`"                                     \
    --define "_buildrootdir `mktemp -d /var/tmp/displayportXXXXXX`" \
    --define "_builddir `mktemp -d /var/tmp/displayportXXXXXX`"     \
    --define "_release $(RELEASE)"                                  \
    --define "_daemon_version $(DAEMON_VERSION)"                    \
    --define "_version $(VERSION)"                                  \
    --define "_tmppath `mktemp -d /var/tmp/displayportXXXXXX`"      \

BUILD_DEFINES_GITHUB_EVDI = --define "_github 1"

$(RPM): $(BUILD_DEPS)
	rpmbuild -bb $(BUILD_DEFINES) displaylink.spec --target=$(ARCH)

$(SRPM): $(BUILD_DEPS)
	rpmbuild -bs $(BUILD_DEFINES) displaylink.spec

$(RPM_GITHUB_EVDI): $(BUILD_DEPS_GITHUB_EVDI)
	rpmbuild -bb $(BUILD_DEFINES) $(BUILD_DEFINES_GITHUB_EVDI) $(EXTRA_DEFINES) displaylink.spec --target=$(ARCH)

$(SRPM_GITHUB_EVDI): $(BUILD_DEPS_GITHUB_EVDI)
	rpmbuild -bs $(BUILD_DEFINES) $(BUILD_DEFINES_GITHUB_EVDI) displaylink.spec
