# Assisted-by: Claude Opus 5.5

Name:           cryptsetup-suspend
Version:        0.1.0
Release:        1%{?dist}
Summary:        Wipe LUKS volume keys from memory on system suspend

License:        GPL-3.0-or-later AND GPL-2.0-or-later
# Port of debian/scripts/suspend from the Debian cryptsetup package
URL:            https://github.com/besendorf/cryptsetup-suspend
Source0:        %{url}/archive/v%{version}/%{name}-%{version}.tar.gz

BuildRequires:  gcc
BuildRequires:  make
BuildRequires:  pkgconfig(libcryptsetup)
BuildRequires:  systemd-rpm-macros

Requires:       coreutils
Requires:       grep
Requires:       systemd
Requires:       %{_sbindir}/cryptsetup
Requires:       %{_sbindir}/modprobe
Requires:       %{_bindir}/openvt
Requires:       %{_bindir}/ldd
Requires:       %{_bindir}/findmnt
Requires:       %{_bindir}/mount

%description
cryptsetup-suspend suspends all active LUKS devices before the system
suspends to RAM, which wipes their volume keys from memory, and asks for
the passphrases to resume them when the system wakes up. This protects the
keys against attacks that read the memory of a suspended machine, such as
cold-boot attacks.

It hooks a wrapper into the system suspend service that runs the suspend
and resume from a minimal root directory in RAM, so nothing needs to be
read from the suspended devices.

This is a port of the cryptsetup-suspend package from Debian.

%prep
%autosetup

%build
%set_build_flags
%make_build \
    PREFIX=%{_prefix} \
    SYSCONFDIR=%{_sysconfdir} \
    LIBEXECDIR=%{_libexecdir}/%{name} \
    SYSTEMDUTILDIR=%{_prefix}/lib/systemd \
    UNITDIR=%{_unitdir} \
    MANDIR=%{_mandir} \
    OPENVT=%{_bindir}/openvt

%install
%make_install \
    PREFIX=%{_prefix} \
    SYSCONFDIR=%{_sysconfdir} \
    LIBEXECDIR=%{_libexecdir}/%{name} \
    SYSTEMDUTILDIR=%{_prefix}/lib/systemd \
    UNITDIR=%{_unitdir} \
    MANDIR=%{_mandir} \
    OPENVT=%{_bindir}/openvt

%check
make check

# No scriptlets: systemd's file triggers reload the manager when the drop-in
# is installed or removed.

%files
%license LICENSES/GPL-3.0-or-later.txt LICENSES/GPL-2.0-or-later.txt
%doc README.md NOTICE
%config(noreplace) %{_sysconfdir}/cryptsetup-suspend.conf
%dir %{_libexecdir}/%{name}
%{_libexecdir}/%{name}/cryptsetup-suspend
%{_libexecdir}/%{name}/cryptsetup-suspend-wrapper
%dir %{_unitdir}/systemd-suspend.service.d
%{_unitdir}/systemd-suspend.service.d/cryptsetup-suspend.conf
%{_mandir}/man7/cryptsetup-suspend.7*

%changelog
* Wed Dec 09 2026 Janik Besendorf <janik@besendorf.org> - 0.1.0-1
- Initial package, ported from the Debian cryptsetup-suspend package
  (cryptsetup 2:2.8.9-1)
- Assisted-by: Claude Opus 5.5
