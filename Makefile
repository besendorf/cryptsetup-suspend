# Makefile for cryptsetup-suspend
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Assisted-by: Claude Opus 5.5

NAME            = cryptsetup-suspend
VERSION         = 0.1.0

PREFIX         ?= /usr
SYSCONFDIR     ?= /etc
LIBEXECDIR     ?= $(PREFIX)/libexec/$(NAME)
SYSTEMDUTILDIR ?= $(PREFIX)/lib/systemd
UNITDIR        ?= $(SYSTEMDUTILDIR)/system
MANDIR         ?= $(PREFIX)/share/man
OPENVT         ?= $(PREFIX)/bin/openvt
DESTDIR        ?=

CC             ?= cc
PKG_CONFIG     ?= pkg-config
CFLAGS         ?= -O2 -g
WARNFLAGS       = -Wall -Wextra -pedantic -std=gnu11
CRYPTSETUP_CFLAGS := $(shell $(PKG_CONFIG) --cflags libcryptsetup)
CRYPTSETUP_LIBS   := $(shell $(PKG_CONFIG) --libs libcryptsetup)

SUBST = sed -e 's|@LIBEXECDIR@|$(LIBEXECDIR)|g' \
            -e 's|@SYSCONFDIR@|$(SYSCONFDIR)|g' \
            -e 's|@SYSTEMDUTILDIR@|$(SYSTEMDUTILDIR)|g' \
            -e 's|@OPENVT@|$(OPENVT)|g'

GENERATED = src/cryptsetup-suspend src/cryptsetup-suspend-wrapper \
            systemd/cryptsetup-suspend.conf man/cryptsetup-suspend.7

all: $(GENERATED)

src/cryptsetup-suspend: src/cryptsetup-suspend.c
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNFLAGS) $(CRYPTSETUP_CFLAGS) -o $@ $< $(LDFLAGS) $(CRYPTSETUP_LIBS)

src/cryptsetup-suspend-wrapper: src/cryptsetup-suspend-wrapper.in Makefile
	$(SUBST) $< >$@

systemd/cryptsetup-suspend.conf: systemd/cryptsetup-suspend.conf.in Makefile
	$(SUBST) $< >$@

man/cryptsetup-suspend.7: man/cryptsetup-suspend.7.in Makefile
	$(SUBST) $< >$@

check: src/cryptsetup-suspend-wrapper
	sh -n src/cryptsetup-suspend-wrapper
	for f in tests/vm/*.sh; do sh -n "$$f" || exit 1; done
	@if command -v shellcheck >/dev/null; then shellcheck -s sh -e SC3043 src/cryptsetup-suspend-wrapper; fi
	@set -e; tmp=$$(mktemp -d); trap 'rm -rf "$$tmp"' EXIT; \
	    $(CC) $(CPPFLAGS) $(CFLAGS) $(WARNFLAGS) $(CRYPTSETUP_CFLAGS) -o "$$tmp/helper" tests/helper.c $(LDFLAGS) $(CRYPTSETUP_LIBS); \
	    sh tests/check.sh "$$tmp"

install: all
	install -D -m0755 src/cryptsetup-suspend $(DESTDIR)$(LIBEXECDIR)/cryptsetup-suspend
	install -D -m0755 src/cryptsetup-suspend-wrapper $(DESTDIR)$(LIBEXECDIR)/cryptsetup-suspend-wrapper
	install -D -m0644 systemd/cryptsetup-suspend.conf $(DESTDIR)$(UNITDIR)/systemd-suspend.service.d/cryptsetup-suspend.conf
	install -D -m0644 cryptsetup-suspend.conf $(DESTDIR)$(SYSCONFDIR)/cryptsetup-suspend.conf
	install -D -m0644 man/cryptsetup-suspend.7 $(DESTDIR)$(MANDIR)/man7/cryptsetup-suspend.7

dist:
	rm -rf $(NAME)-$(VERSION)
	mkdir $(NAME)-$(VERSION)
	cp -r --parents Makefile README.md NOTICE LICENSES cryptsetup-suspend.conf \
		cryptsetup-suspend.spec src/cryptsetup-suspend.c \
		src/cryptsetup-suspend-wrapper.in systemd/cryptsetup-suspend.conf.in \
		man/cryptsetup-suspend.7.in tests $(NAME)-$(VERSION)/
	find $(NAME)-$(VERSION) -type d -exec chmod 0755 {} +
	find $(NAME)-$(VERSION) -type f -exec chmod 0644 {} +
	chmod 0755 $(NAME)-$(VERSION)/tests/vm/*.sh $(NAME)-$(VERSION)/tests/vm/*.py
	tar --owner=0 --group=0 --numeric-owner -czf $(NAME)-$(VERSION).tar.gz $(NAME)-$(VERSION)
	rm -rf $(NAME)-$(VERSION)

clean:
	rm -f $(GENERATED) $(NAME)-$(VERSION).tar.gz

.PHONY: all check install dist clean
