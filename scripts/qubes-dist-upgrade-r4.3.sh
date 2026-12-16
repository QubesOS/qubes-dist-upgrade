#!/bin/bash

# Frédéric Pierret (fepitre) frederic.pierret@qubes-os.org

set -e
shopt -s nullglob
if [ "${VERBOSE:-0}" -ge 2 ] || [ "${DEBUG:-0}" -eq 1 ]; then
    set -x
fi

scriptsdir=/usr/lib/qubes
boot_backup_path=/boot/qubes42upgrade-backup

#-----------------------------------------------------------------------------#

usage() {
echo "

This script is used for updating current QubesOS R4.2 to R4.3.

Options:
    --update, -t                       (STAGE 1) Update of dom0, TemplatesVM and StandaloneVM.
    --release-upgrade, -r              (STAGE 2) Update 'qubes-release' for Qubes R4.3.
    --dist-upgrade, -s                 (STAGE 3) Upgrade to Qubes R4.3 and Fedora 41 repositories.
    --template-standalone-upgrade, -l  (STAGE 4) Upgrade templates and standalone VMs to R4.3 repository.
    --finalize, -x                     (STAGE 5) Finalize upgrade. It does:
                                         - resync applications and features
                                         - create LVM devices cache
                                         - update PCI device IDs
                                         - enable minimal-netvm / minimal-usbvm services
                                         - cleanup salt states
                                         - enable preloaded disposables if system has more than 15GB memory
    --check-supported-templates        (STAGE 6) Check if all templates are supported
    --all-pre-reboot                   Execute stages 1 to 3
    --all-post-reboot                  Execute stages 4 to 6

    --assumeyes, -y                    Automatically answer yes for all questions.
    --usbvm, -u                        Current UsbVM defined (default 'sys-usb').
    --netvm, -n                        Current NetVM defined (default 'sys-net').
    --updatevm, -f                     Current UpdateVM defined (default 'sys-firewall').
    --skip-template-upgrade, -j        Don't upgrade TemplateVM to R4.3 repositories.
    --skip-standalone-upgrade, -k      Don't upgrade StandaloneVM to R4.3 repositories.
    --only-update                      Apply STAGE 4 and resync appmenus only to
                                       selected qubes (comma separated list).
    --keep-running                     List of extra VMs to keep running during update (comma separated list).
                                       Can be useful if multiple updates proxy VMs are configured.
    --max-concurrency                  How many TemplateVM/StandaloneVM to update in parallel in STAGE 1
                                       (default 4).
    --enable-current-testing, -e       Enable current-testing repositories for the update time.
                                       The enabling with this option do not persist after
                                       successful update. If you want to keep it enabled,
                                       use the normal method instead.
"

    exit 1
}

confirm() {
    read -r -p "${1} [y/N] " response
    case "$response" in
        [yY])
            true
            ;;
        *)
            false
            ;;
    esac
}

update_prechecks() {
    echo "INFO: Please wait while running pre-checks..."
    if qvm-check -q "$updatevm" 2>/dev/null; then
        if ! qvm-run -q "$updatevm" "command -v dnf"; then
           echo "ERROR: UpdateVM ($updatevm) should on a template that have 'dnf' installed - at least Fedora 37, Debian 11, or Whonix 16."
           exit 1
        fi
    fi
}

shutdown_nonessential_vms() {

    if ! systemctl is-active -q qubesd.service; then
        # qubesd not running anymore in later upgrade stages
        return
    fi
    mapfile -t running_vms < <(qvm-ls --running --raw-list --fields name)
    keep_running=( dom0 "$usbvm" "${updatevm_deps[@]}" "${extra_keep_running[@]}" )
    # all the updates-proxy targets
    if [ -e "/etc/qubes-rpc/policy/qubes.UpdatesProxy" ]; then
        mapfile -t updates_proxy < <(grep '^\s*[^#].*target=' /etc/qubes-rpc/policy/qubes.UpdatesProxy | cut -d = -f 2)
        keep_running+=( "${updates_proxy[@]}" )
    fi
    if [ -e "/etc/qubes/policy.d" ]; then
        mapfile -t updates_proxy_new < <(grep qubes.UpdatesProxy /etc/qubes/policy.d/*.policy | grep '^\s*[^#].*target=' | cut -d = -f 2)
        keep_running+=( "${updates_proxy_new[@]}" )
    fi

    for vm in "${keep_running[@]}"
    do
        for i in "${!running_vms[@]}"
        do
            if [ "${running_vms[i]}" == "$vm" ]; then
                unset "running_vms[i]"
            fi
        done
    done

    # Ask before shutdown
    if [ ${#running_vms[@]} -gt 0 ]; then
        if [ "$assumeyes" == "1" ] || confirm "---> Allow shutdown of unnecessary VM (use --keep-running to exclude some): ${running_vms[*]}?"; then
            qvm-shutdown --wait "${running_vms[@]}"
        else
            exit 0
        fi
    fi
}

get_root_volume_name() {
    local root_dev root_volume
    root_dev=$(df --output=source / | tail -1)
    case "$root_dev" in (/dev/mapper/*) ;; (*) return;; esac
    root_volume=$(lvs --no-headings --separator=/ -o vg_name,lv_name "$root_dev" | tr -d ' ')
    case "$root_volume" in (*/) return;; esac
    echo "$root_volume"
}

get_root_group_name() {
    local root_dev root_volume
    root_dev=$(df --output=source / | tail -1)
    case "$root_dev" in (/dev/mapper/*) ;; (*) return;; esac
    root_group=$(lvs --no-headings -o vg_name "$root_dev" | tr -d ' ')
    echo "$root_group"
}

get_volume_type() {
    lvs --noheadings --options lv_layout "$1" | tr -d ' '
}

# Check that LVM thin pools have enough free space for the upgrade. Running
# out of space in a thin pool (data or metadata) during the upgrade can leave
# dom0 and/or the qubes unusable. Thin pools may be overcommitted, so the
# free space reported by filesystems (and checked by dnf) cannot be trusted.
check_free_space() {
    local stage="$1"
    local root_vol_name root_pool_vg root_pool_name
    local vg pool size data_pct meta_pct needed_gib free_gib problem problems=()

    if ! command -v lvs >/dev/null; then
        return
    fi

    root_vol_name=$(get_root_volume_name)
    if [ -n "$root_vol_name" ]; then
        root_pool_vg=${root_vol_name%%/*}
        root_pool_name=$(lvs --noheadings -o pool_lv "$root_vol_name" 2>/dev/null | tr -d ' ' || :)
    fi

    while IFS='|' read -r vg pool size data_pct meta_pct; do
        vg=${vg// /}
        [ -n "$vg" ] || continue
        needed_gib=0
        # dom0 upgrade (downloaded packages, rewritten files kept alive by
        # the Qubes42UpgradeBackup snapshot)
        if [ "$vg" = "$root_pool_vg" ] && [ "$pool" = "$root_pool_name" ]; then
            needed_gib=$((needed_gib + min_free_dom0_pool_gib))
        fi
        # templates and standalones upgrade (new volume revisions)
        if [ -n "$(LC_ALL=C lvs --noheadings -o lv_name \
                -S "vg_name=$vg && pool_lv=$pool && lv_name=~^vm-" 2>/dev/null || :)" ]; then
            needed_gib=$((needed_gib + min_free_vm_pool_gib))
        fi
        free_gib=$(awk -v s="$size" -v p="${data_pct:-0}" \
            'BEGIN { printf "%.1f", s * (100 - p) / 100 / 1024^3 }')
        echo "INFO: LVM thin pool $vg/$pool: ${data_pct}% data and ${meta_pct}% metadata used, ${free_gib} GiB free"
        if awk -v f="$free_gib" -v n="$needed_gib" 'BEGIN { exit !(f < n) }'; then
            problems+=( "$vg/$pool has only ${free_gib} GiB free, at least ${needed_gib} GiB is recommended" )
        fi
        if awk -v m="${meta_pct:-0}" -v l="$max_pool_metadata_pct" 'BEGIN { exit !(m >= l) }'; then
            problems+=( "$vg/$pool metadata is ${meta_pct}% full" )
        fi
    done < <(LC_ALL=C lvs --noheadings --units b --nosuffix --separator '|' \
                -o vg_name,lv_name,lv_size,data_percent,metadata_percent \
                -S 'segtype=thin-pool' 2>/dev/null || :)

    if [ "${#problems[@]}" -eq 0 ]; then
        return
    fi
    for problem in "${problems[@]}"; do
        echo "ERROR: Not enough free space: $problem"
    done
    echo "Running out of space in a thin pool during the upgrade can make the system unusable."
    echo "Free some space before continuing, for example by removing unused qubes,"
    echo "old volume revisions (logical volumes ending with '-back', see 'sudo lvs'),"
    echo "or a leftover 'Qubes41UpgradeBackup' snapshot from a previous upgrade."
    if [ "$assumeyes" == "1" ]; then
        echo "Re-run without --assumeyes to continue anyway (NOT RECOMMENDED)."
        exit 1
    fi
    if ! confirm "---> ($stage) Continue anyway (NOT RECOMMENDED)?"; then
        exit 1
    fi
}

# restore legacy policy from .rpmsave files, to not change the policy semantics
restore_rpmsave_policy() {
    local orig_policy_rpmsave_files=( "$@" )
    for policy_file in /etc/qubes-rpc/policy/*.rpmsave; do
        # this works because policy filenames do not have spaces
        if ! [[ "${orig_policy_rpmsave_files[*]}" == *" $policy_file "* ]]; then
            mv "${policy_file}" "${policy_file%.rpmsave}"
        fi
    done
}

has_updated_qubes_version() {
    grep -q 'VERSION_ID=4.3' /etc/os-release || return 1
    xl info xen_version | grep -qF 4.19 || return 1
    rpm -q qubes-core-qrexec-dom0 | grep -qF 4.3 || return 1
}

boot_backup() {
    if [ -d "$boot_backup_path" ]; then
        echo "INFO: $boot_backup_path already exists, not creating new backup"
        return
    fi
    echo "---> INFO: Making /boot backup in $boot_backup_path"
    mkdir -p "$boot_backup_path"
    cp -axl /boot/vmlinuz* /boot/initramfs* /boot/xen* /boot/grub* /boot/config* "$boot_backup_path/"
}

cleanup_boot_backup() {
    if [ -d "$boot_backup_path" ]; then
        echo "INFO: Removing /boot backup from $boot_backup_path"
        rm -rf "$boot_backup_path"
    fi
}

error_handler() {
    errval=$?
    echo ""
    echo "ERROR: upgrade failed! Inspect messages above for details"
    if [ -n "$DIST_UPGRADE_LOGGED" ]; then
        echo "All messages we saved also to $DIST_UPGRADE_LOGGED"
    fi
    echo "Do not continue with the next upgrade stage!"
    echo ""
    exit "$errval"
}

#-----------------------------------------------------------------------------#

# for re-exec with logging
original_command="$0 $*"

if ! OPTS=$(getopt -o tlrsxyu:n:f:jke --long releasever:,help,update,release-upgrade,dist-upgrade,template-standalone-upgrade,finalize,check-supported-templates,all-pre-reboot,all-post-reboot,assumeyes,usbvm:,netvm:,updatevm:,skip-template-upgrade,skip-standalone-upgrade,only-update:,max-concurrency:,keep-running:,enable-current-testing -n "$0" -- "$@"); then
    echo "ERROR: Failed while parsing options."
    exit 1
fi

eval set -- "$OPTS"

# Common DNF options
dnf_opts_noclean='--best --allowerasing'
extra_keep_running=()
check_supported=
enable_current_testing=

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h | --help) usage ;;
        --releasever)
            if [ "$2" != "4.3" ]; then
                echo "Unsupported --releasever" >&2
                exit 1
            fi
            shift
            ;;
        --all-pre-reboot)
            update=1
            release_upgrade=1
            dist_upgrade=1
            ;;
        --all-post-reboot)
            template_standalone_upgrade=1
            finalize=1
            check_supported=1
            ;;
        -t | --update ) update=1;;
        -l | --template-standalone-upgrade) template_standalone_upgrade=1;;
        -r | --release-upgrade) release_upgrade=1;;
        -s | --dist-upgrade ) dist_upgrade=1;;
        --check-supported-templates ) check_supported=1;;
        -y | --assumeyes ) assumeyes=1;;
        -u | --usbvm ) usbvm="$2"; shift ;;
        -n | --netvm ) netvm="$2"; shift ;;
        -f | --updatevm ) updatevm="$2"; shift ;;
        --only-update) only_update="$2"; shift ;;
        --keep-running) IFS=, read -ra extra_keep_running <<<"$2"; shift ;;
        --max-concurrency) max_concurrency="$2"; shift ;;
        -j | --skip-template-upgrade ) skip_template_upgrade=1;;
        -k | --skip-standalone-upgrade ) skip_standalone_upgrade=1;;
        -x | --finalize ) finalize=1;;
        -e | --enable-current-testing )
            enable_current_testing=1
            dnf_opts_noclean+=' --enablerepo=qubes-dom0-current-testing'
            ;;
    esac
    shift
done

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: This script must be run with root permissions"
    exit 1
fi

if [ -z "$DIST_UPGRADE_LOGGED" ]; then
    log_path=/var/log/qubes-dist-upgrade.log
    echo "INFO: Saving log to $log_path"
    echo "Starting '$original_command' at $(date -R)" >> "$log_path"
    exec script -q -e -c "DIST_UPGRADE_LOGGED=$log_path $original_command" -a "$log_path"
    echo "ERROR: failed to log output"
    exit 1
fi

trap error_handler ERR

if [ "$assumeyes" == "1" ];  then
    dnf_opts_noclean="${dnf_opts_noclean} -y"
fi

dnf_opts="--clean ${dnf_opts_noclean}"

# Default values
usbvm="${usbvm:-sys-usb}"
netvm="${netvm:-sys-net}"
if [ -z "${updatevm-}" ]; then
    # don't worry if getting updatevm fails - if qubes-prefs doesn't work
    # anymore, updatevm is useless too (it's used via qubes-dom0-update which
    # checks for that independently)
    updatevm=$(qubes-prefs updatevm 2>/dev/null || :)
fi
updatevm_deps=( "$netvm" "$updatevm" )
max_concurrency="${max_concurrency:-4}"
# Free space (in GiB) required in the thin pool holding dom0 root and in each
# thin pool holding qubes volumes, and the maximum thin pool metadata usage
min_free_dom0_pool_gib=6
min_free_vm_pool_gib=10
max_pool_metadata_pct=90

# Run prechecks first
update_prechecks

# Automatically add qubes providing dom0 input devices to remain powered on
if which xinput > /dev/null; then
    mapfile -t xinput_qubes <<< "$(xinput list --name-only | sed -n 's/\(^[a-zA-Z][a-zA-Z0-9_-]*\):.*$/\1/p')"
    for qube in "${xinput_qubes[@]}"
    do
        if qvm-check -q "$qube" 2>/dev/null; then
            echo "INFO: Found $qube providing input devices. It will be kept running."
            extra_keep_running+=( "$qube" )
        fi
    done
else
    echo "WARNING: Unable to detect qubes providing input devices. PLease provide them using --keep-running option."
fi

# Add parent(s) of updatevm - for example sys-firewall for sys-whonix
if [ -n "$updatevm" ]; then
    parent=$(qvm-prefs "$updatevm" netvm || :)
    while [ -n "$parent" ]; do
        if [ "$parent" != "$netvm" ] && [[ ! " ${extra_keep_running[*]} " = *" $parent "* ]]; then
            updatevm_deps+=( "$parent" )
        fi
        parent=$(qvm-prefs "$parent" netvm || :)
    done
fi

# shellcheck disable=SC1003
echo 'WARNING: /!\ MAKE SURE YOU HAVE MADE A BACKUP OF ALL YOUR VMs AND dom0 DATA /!\'
if [ "$assumeyes" == "1" ] || confirm "-> Launch upgrade process?"; then
    # Shutdown nonessential VMs
    shutdown_nonessential_vms

    if [ "$update" = "1" ] && [ "$(rpm -q --qf='%{VERSION}' qubes-release)" = "4.3" ]; then
        echo "---> (STAGE 1) Updating dom0... already done, skipping"
        update=
    fi

    if [ "$update" == "1" ]; then
        check_free_space "STAGE 1"
        root_vol_name=$(get_root_volume_name)
        root_group_name=$(get_root_group_name)
        if [ -z "$root_vol_name" ]; then
            echo "---> (STAGE 1) Skipping dom0 snapshot - no LVM volume found"
        elif [ "$(get_volume_type "$root_vol_name")" != "thin,sparse" ] ; then
            echo "---> (STAGE 1) Skipping dom0 snapshot - no not a thin volume"
        elif lvs "$root_group_name/Qubes42UpgradeBackup" > /dev/null 2>&1 ; then
            echo "---> (STAGE 1) Skipping dom0 snapshot - snapshot already exists. If you want to make a snapshot anyway, remove the existing one using lvremove $root_group_name/Qubes42UpgradeBackup"
        elif [ "$assumeyes" == "1" ] || confirm "---> (STAGE 1) Do you want to make a dom0 snapshot?"; then
            # make a dom0 snapshot
            lvcreate -n Qubes42UpgradeBackup -s "$root_vol_name"
            echo "--> If upgrade to 4.3 fails, you can restore your dom0 snapshot with sudo lvconvert --merge $root_group_name/Qubes42UpgradeBackup. Reboot after restoration."
        fi
        boot_backup

        # Ensure 'gui' and 'qrexec' in default template used
        # for management else 'qubesctl' will failed
        management_template="$(qvm-prefs "$(qubes-prefs management_dispvm)" template)"
        if [ -n "$management_template" ]; then
            qvm-features "$management_template" gui 1
            qvm-features "$management_template" qrexec 1
        else
            echo "ERROR: Cannot find default management template."
            exit 1
        fi

        echo "---> (STAGE 1) Updating dom0..."
        # shellcheck disable=SC2086
        qubes-dom0-update $dnf_opts
        echo "---> (STAGE 1) Updating Templates VMs and StandaloneVMs..."
        if [ -n "$only_update" ]; then
            qubes-vm-update --targets="${only_update}" --max-concurrency="$max_concurrency" --force-update
        else
            if [ "$skip_template_upgrade" != 1 ]; then
                qubes-vm-update \
                    --templates \
                    --max-concurrency="$max_concurrency" \
                    --force-update
            fi
            if [ "$skip_standalone_upgrade" != 1 ]; then
                qubes-vm-update \
                    --standalones \
                    --max-concurrency="$max_concurrency" \
                    --force-update
            fi
        fi

        # Shutdown nonessential VMs again if some would have other NetVM than UpdateVM (e.g. sys-whonix)
        shutdown_nonessential_vms

        # Restart UpdateVM with updated templates (several fixes)
        qvm-shutdown --wait --force "$updatevm"
        qvm-start "$updatevm"
    fi

    if [ "$release_upgrade" == "1" ]; then
        echo "---> (STAGE 2) Upgrading 'qubes-release'..."
        rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-qubes-4.3-primary
        if [ "$(rpm -q --qf='%{VERSION}' qubes-release)" != "4.3" ]; then
            qubes-dom0-update $dnf_opts --action=update --releasever=4.3 qubes-release
        fi
        rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-41-primary
        if ! grep -q fc41 /etc/yum.repos.d/qubes-dom0.repo; then
            echo "WARNING: /etc/yum.repos.d/qubes-dom0.repo is not updated to R4.3 version"
            if [ -f /etc/yum.repos.d/qubes-dom0.repo ] && \
                    grep -q fc41 /etc/yum.repos.d/qubes-dom0.repo.rpmnew; then
                echo "INFO: Found R4.3 repositories in /etc/yum.repos.d/qubes-dom0.repo.rpmnew"
                if [ "$assumeyes" == "1" ] || confirm "---> Replace qubes-dom0.repo with qubes-dom0.repo.rpmnew?"; then
                    mv --backup=simple --suffix=.bak /etc/yum.repos.d/qubes-dom0.repo.rpmnew \
                                /etc/yum.repos.d/qubes-dom0.repo
                    echo "INFO: Old /etc/yum.repos.d/qubes-dom0.repo saved with .bak extension"
                fi
            fi
        fi
    fi

    if [ "$dist_upgrade" == "1" ]; then
        echo "---> (STAGE 3) Upgrading to QubesOS R4.3 and Fedora 41 repositories..."
        if [ "$(rpm -q --qf='%{VERSION}' qubes-release)" != "4.3" ]; then
            echo "ERROR: qubes-release package is not at 4.3 version yet, complete STAGE 2 first"
            exit 1
        fi
        check_free_space "STAGE 3"
        # xscreensaver remains unsuable while upgrading
        # it's impossible to unlock it due to PAM update
        echo "INFO: Xscreensaver has been killed. Desktop won't lock before next reboot."
        pkill xscreensaver || true

        # Extra packages
        packages=( "xfce4-screensaver" )
        qubes-dom0-update $dnf_opts --downloadonly "${packages[@]}"

        # Don't clean cache of previous transaction for the requested packages.
        # shellcheck disable=SC2086
        qubes-dom0-update ${dnf_opts_noclean} --downloadonly --force-xen-upgrade --action=distro-sync || exit_code=$?
        if [ -z "$exit_code" ] || [ "$exit_code" == 100 ]; then
            if [ "$assumeyes" == "1" ] || confirm "---> Shutdown all qubes (requested keep running and input devices qubes will remain powered on)?"; then
                qvm_shutdown_exclude=()
                for qube in "${extra_keep_running[@]}"; do
                    qvm_shutdown_exclude+=("--exclude=$qube")
                done
                qvm-shutdown --wait --all --force "${qvm_shutdown_exclude[@]}"

                rpmsave_policy_files_before=( "/etc/qubes-rpc/policy/"*.rpmsave )

                # fc37's audit preun is buggy and fails if it isn't running
                if rpm -q audit >/dev/null; then
                    systemctl start auditd.service ||:
                fi

                update_ret=0
                # distro-sync phase
                if [ "$assumeyes" == 1 ]; then
                    dnf distro-sync -y --exclude="kernel-$(uname -r)" --best --allowerasing || update_ret=$?
                else
                    dnf distro-sync --exclude="kernel-$(uname -r)" --best --allowerasing || update_ret=$?
                fi
                # fixup the policy regardless of the result
                restore_rpmsave_policy "${rpmsave_policy_files_before[@]}"

                if [ "$update_ret" -ne 0 ]; then
                    exit "$update_ret"
                fi

                autostart_before=$(systemctl list-units --plain --quiet --all --full 'qubes-vm@*.service' | cut -f 1 -d ' ')
                systemctl preset-all || :
                if [ -n "$autostart_before" ]; then
                    systemctl enable $autostart_before
                fi

                # Replace xscreensaver with xfce4-screensaver
                if [ "$assumeyes" == 1 ]; then
                    dnf swap --allowerasing -y xscreensaver-base xfce4-screensaver
                else
                    dnf swap --allowerasing xscreensaver-base xfce4-screensaver
                fi

            else
                echo "WARNING: dist-upgrade stage canceled."
            fi
        else
            false
        fi
        echo "INFO: Please ensure you have completed stages 1, 2 and 3 and reboot before continuing."
    fi

    if { [ "$template_standalone_upgrade" == 1 ] || [ "$finalize" == 1 ]; } && ! has_updated_qubes_version; then
        echo "ERROR: Cannot continue to STAGE 4, dom0 is not R4.3 yet. Any error happened in previous stages?"
        exit 1
    fi

    if [ "$template_standalone_upgrade" == 1 ]; then
        echo "---> (STAGE 4) Upgrade templates and standalone VMs to R4.3 repository..."
        check_free_space "STAGE 4"
        if [ "$skip_template_upgrade" != 1 ]; then
            mapfile -t template_vms < <(qvm-ls --raw-data --fields name,klass | grep 'TemplateVM$' | cut -d '|' -f 1)
        fi
        if [ "$skip_standalone_upgrade" != 1 ]; then
            mapfile -t standalone_vms < <(qvm-ls --raw-data --fields name,klass | grep 'StandaloneVM$' | cut -d '|' -f 1)
        fi
        if [ "$skip_template_upgrade" != 1 ] || [ "$skip_standalone_upgrade" != 1 ]; then
            mapfile -t all_vms < <(echo "${template_vms[@]}" "${standalone_vms[@]}")
        fi
        if [ -n "$only_update" ]; then
            IFS=, read -ra all_vms <<<"${only_update}"
        fi
        if [ "${#all_vms[*]}" -gt 0 ]; then
            for vm in ${all_vms[*]};
            do
                if ! qvm-features "$vm" qrexec >/dev/null; then
                    echo "----> Skipping update of $vm, no qrexec detected"
                    continue
                fi
                if [ "$(qvm-features "$vm" qubes-agent-version || :)" = 4.3 ]; then
                    echo "----> Skipping update of $vm, already updated to 4.3"
                    continue
                fi
                echo "----> Upgrading $vm..."
                if [ "$(qvm-volume info "$vm:root" revisions_to_keep)" == 0 ]; then
                    echo "WARNING: No snapshot backup history is setup (revisions_to_keep = 0). We cannot revert upgrade in case of any issue."
                    if [ "$assumeyes" != "1" ] && ! confirm "-> Continue?"; then
                        exit 1
                    fi
                fi
                qvm-run -q "$vm" "rm QubesIncoming/dom0/qubes-dist-upgrade-r4.3-vm.sh" || true
                qvm-copy-to-vm "$vm" "$scriptsdir/qubes-dist-upgrade-r4.3-vm.sh"
                exit_code=
                opt=
                if [ "$enable_current_testing" ]; then
                    opt=--enable-current-testing
                fi
                qvm-run -q -u root -p "$vm" "user=\$(qubesdb-read /default-user || echo user); path=/home/\$user/QubesIncoming/dom0/qubes-dist-upgrade-r4.3-vm.sh; bash \"\$path\" $opt && rm -f \"\$path\"" || exit_code=$?
                qvm-shutdown --wait "$vm"
                if [ -n "$exit_code" ]; then
                    case "$exit_code" in
                        2)
                            echo "ERROR: Unsupported distribution for $vm."
                            echo "It may still work under R4.3 but it will not get new features, nor important updates (including security fixes)."
                            echo "Consider switching to supported distribution - see https:///www.qubes-os.org/doc/supported-releases/"
                            ;;
                        3)
                            echo "ERROR: An error occurred during upgrade transaction for $vm."
                            ;;
                        *)
                            echo "ERROR: A general error occurred while upgrading $vm (exit code $exit_code)."
                            ;;
                    esac
                    if [ "$assumeyes" != "1" ] && ! confirm "-> Continue?"; then
                        echo "REVERTING template to pre-ugrade state"
                        qvm-volume revert "$vm":root
                        exit 1
                    fi
                fi
            done
        fi
        # Shutdown nonessential VMs again if some would have other NetVM than UpdateVM (e.g. sys-whonix)
        shutdown_nonessential_vms
    fi

    # Executing post upgrade tasks
    if [ "$finalize" == 1 ]; then
        echo "---> (STAGE 5) Synchronizing menu entries and supported features"
        if [ "$skip_template_upgrade" != 1 ]; then
            mapfile -t template_vms < <(qvm-ls --raw-data --fields name,klass | grep 'TemplateVM$' | cut -d '|' -f 1)
        fi
        if [ "$skip_standalone_upgrade" != 1 ]; then
            mapfile -t standalone_vms < <(qvm-ls --raw-data --fields name,klass | grep 'StandaloneVM$' | cut -d '|' -f 1)
        fi
        if [ "$skip_template_upgrade" != 1 ] || [ "$skip_standalone_upgrade" != 1 ]; then
            mapfile -t all_vms < <(echo "${template_vms[@]}" "${standalone_vms[@]}")
        fi
        if [ -n "$only_update" ]; then
            IFS=, read -ra all_vms <<<"${only_update}"
        fi
        if [ "${#all_vms[*]}" -gt 0 ]; then
            for vm in ${all_vms[*]};
            do
                if ! qvm-run -u root --service "$vm" qubes.PostInstall; then
                    echo "WARNING: Failed to execute qubes.PostInstall in $vm."
                fi
                qvm-shutdown "$vm"
            done
        fi
        user=$(groupmems -l -g qubes | cut -f 1 -d ' ')
        runuser -u "$user" -- qvm-appmenus --all --update

        echo "---> (STAGE 5) Creating LVM devices cache"
        if [ -n "$(vgs)" ]; then
            vgimportdevices --all
        else
            lvmdevices --refresh --update
        fi

        echo "---> (STAGE 5) Updating PCI device IDs"
        "$scriptsdir/qubes-dist-upgrade-r4.3-pci.py"

        echo "---> (STAGE 5) Enabling minimal-netvm / minimal-usbvm services"
        "$scriptsdir/qubes-dist-upgrade-r4.3-minimal-sys.py"

        echo "---> (STAGE 5) Cleaning up salt"
        echo "Error on ext_pillar interface qvm_prefs is expected"
        qubesctl saltutil.clear_cache
        qubesctl saltutil.sync_all

        echo "---> (STAGE 5) Adjusting default kernel"
        default_kernel="$(qubes-prefs default-kernel)"
        default_kernel_path="/var/lib/qubes/vm-kernels/$default_kernel"
        default_kernel_package="$(rpm --qf '%{NAME}' -qf "$default_kernel_path")"
        if [ "$default_kernel_package" = "kernel-qubes-vm" ]; then
            new_kernel=$(rpm -q --qf '%{VERSION}-%{RELEASE}\n'  kernel-qubes-vm | sort -V | tail -1)
            new_kernel="${new_kernel/.qubes/}"
            if ! [ -e "/var/lib/qubes/vm-kernels/$new_kernel" ]; then
                echo "ERROR: Kernel $new_kernel installed but /var/lib/qubes/vm-kernels/$new_kernel is missing!"
                exit 1
            fi
            echo "Changing default kernel from $default_kernel to $new_kernel"
            qubes-prefs default-kernel "$new_kernel"
        fi

        root_vol_name=$(get_root_volume_name)
        if [ "$root_vol_name" ]; then
            root_group_name=$(get_root_group_name)
            if lvs "$root_group_name/Qubes42UpgradeBackup" > /dev/null 2>&1; then
                if [ "$assumeyes" == "1" ]; then
                    lvremove -f "$root_group_name/Qubes42UpgradeBackup"
                else
                    lvremove "$root_group_name/Qubes42UpgradeBackup"
                fi
            fi
        fi

        cleanup_boot_backup

        if [ "$(xl info total_memory)" -ge 15000 ]; then
            echo "--> (STAGE 5) Enabling disposable qubes preloading"
            qubesctl top.enable qvm.disposable-preload pillar=True
            qubesctl state.apply qvm.disposable-preload
        else
            echo "--> (STAGE 5) Preloading disposable qubes skipped (below 15GB RAM)"
        fi
    fi

    if [ -n "$check_supported" ]; then
        echo "---> (STAGE 6) Checking if all templates (and standalones) are supported in R4.3"
        for line in $(qvm-ls --raw-data --fields name,klass); do
            name=${line%|*}
            klass=${line#*|}
            if [ "$klass" != "TemplateVM" ] && [ "$klass" != "StandaloneVM" ]; then
                continue
            fi
            dist=$(qvm-features "$name" os-distribution || :)
            dist_ver=$(qvm-features "$name" os-version || :)
            case "$dist" in
                fedora)
                    if [ "$dist_ver" -ge 41 ]; then
                        echo "$name: supported in R4.3"
                    else
                        echo "$name: UNSUPPORTED in R4.3 - upgrade to a newer version"
                    fi
                    ;;
                debian)
                    if [ "$dist_ver" -ge 12 ]; then
                        echo "$name: supported in R4.3"
                    else
                        echo "$name: UNSUPPORTED in R4.3 - upgrade to a newer version"
                    fi
                    ;;
                whonix)
                    if [ "$dist_ver" -ge 17 ]; then
                        echo "$name: supported in R4.3"
                    else
                        echo "$name: UNSUPPORTED in R4.3 - upgrade to a newer version"
                    fi
                    ;;
            esac
        done
    fi
fi
