#!/usr/bin/env bash
set -euo pipefail

PKG_CSV="$HOME/Documents/pacmanpkgs.csv"

# FUNCTION: check_for_updates()
# Check for updates and additionally see if any affect GPU
check_for_updates() {
    echo ":: Checking For Updates..."

    # detect anything related that may be important to alert on (e.g. on the GPU graphics stack)
    checkupdates | awk '/cachyos|proton|nvidia|amd|wine|xorg|wayland|archlinux|faugus|steam|vulkan|firmware|drm/ {
        if (!found) {
                important = "\033[36m─── INCLUDES THE FOLLOWING ───\033[0m\n";
                found = 1;
            }
            important = important $1 " " $4 "\n";
        }
        END {
            if (NR > 0) {
                printf "Updates Available: %d\n", NR;
                if (found) printf "%s", important;
            } else {
                print "Nothing to upgrade. System is up to date!"
            }
        }'
}

# FUNCTION: sync_and_update_csv()
# use pacman -Q as source of truth and update the maintained CSV file accordingly
sync_and_update_csv() {
    local systemlist currentdate timestamp raw_timestamp hasNewlyInstalled

    if [ -f "$PKG_CSV" ]; then
        local temp_file="${PKG_CSV}.tmp"
        currentdate="$(date +"%Y-%m-%d")"
        hasNewlyInstalled=false

        echo "$CSV_header" > "$temp_file"
        # Process all installed packages using pacman -Q
        systemlist=$(pacman -Q)
        while read -r package version; do
            local csv_line=$(awk -F',' -v pkg="$package" '$1 == pkg {print $0; exit}' "$PKG_CSV")
            if [ -n "$csv_line" ]; then
                # Existing package now check for version udpate
                local old_version=$(awk -F',' -v pkg="$package" '$1 == pkg {print $2; exit}' "$PKG_CSV")

                if [ "$version" != "$old_version" ]; then
                    # this package was upgraded last time the CSV was synced
                    raw_timestamp=$(awk -v ppkg="$package" 'index($0, ppkg) && /upgraded/{print substr($1, 2, length($1) - 2)}' /var/log/pacman.log | tail -n 1)
                    if [ -n "$raw_timestamp" ]; then
                        timestamp=$(date -d "$raw_timestamp" +"%Y-%m-%d %H:%M:%S")
                        if [ -n "$timestamp" ]; then
                            echo "${package},${version},${old_version},${timestamp}" >> "$temp_file"
                        else
                            # log file was rotated so original timestamp no longer available
                            echo "$csv_line" >> "$temp_file"
                        fi
                    fi
                else
                    # No version changed so keep existing row
                    echo "$csv_line" >> "$temp_file"
                fi
            else
                # Newly installed package
                hasNewlyInstalled=true
                local install_date
                # Get the install date (use 2>/dev/null to suppress error output if not found)
                install_date=$(date -d "$(pacman -Qi "$package" 2>/dev/null | awk -F': ' '/Install Date/ {print $2}')" "+%Y-%m-%d %H:%M:%S")
                echo "${package},${version},,${install_date}" >> "$temp_file"
            fi
        done <<< "$systemlist"

        # cleanup
        if [ "$hasNewlyInstalled" = true ]; then
            local backup_file="${PKG_CSV}.bak"
            cp "$PKG_CSV" "$backup_file" && echo ":: $PKG_CSV synchronized."
        fi
        mv "$temp_file" "$PKG_CSV" && echo ":: $PKG_CSV updated."
    else
        echo -e "Create $PKG_CSV and add:\n'package_name,current_version,prev_version,last_updated'\nSave file, then re-run this script with -u flag"
    fi
}

# FUNCTION: check_new_config_clash()
# print a list of config files that have changed and require manual intervention
check_new_config_clash() {
    mapfile -t pacfiles < <(pacdiff -o)
    if ((${#pacfiles[@]})); then
        printf '\n(%d) \e[31mConfiguration file(s) requiring attention:\e[0m\n' "${#pacfiles[@]}"
        printf '  %s\n' "${pacfiles[@]}"
    fi
}

# FUNCTION: print_todays_updates()
# print a list of pkgs updated today (today's current date)
print_todays_updates() {
    local explicit nativenondep diff testing

    testing=$( (grep "$(date +"%Y-%m-%d")" $PKG_CSV | column -s, -t) || true )
    if [ -n "${testing-}" ]; then
        echo "─────────────────────────────────────────────────────────────────────────────────────────────────────────"
        echo "$testing"
        echo "─────────────────────────────────────────────────────────────────────────────────────────────────────────"
    fi
    explicit=$(pacman -Qqe | wc -l)
    nativenondep=$(pacman -Qqent | wc -l)
    echo "$(pacman -Qq | wc -l) packages installed"
    printf "%4s packages explicitly installed (%s are independent)\n" $explicit $nativenondep
    check_new_config_clash
}

# FUNCTION: create_backups()
# Create a backup of cached packages if required
create_backups() {
    local src dst files

    src="/var/cache/pacman/pkg"
    dst="$HOME/Documents/"
    files=("$src"/*)
    if (( ${#files[@]} )); then
        mv -- "${files[@]}" "$dst"/
    else
        echo "No files to move in $src"
    fi
}

# FUNCTION: check_cachyosmirrors()
# Check the CachyOS mirrors API for partial or error status against top 10 mirror list in system
check_cachyosmirrors() {
    local mirrorsAPI systemMirrorsListing jsonExtract

    mirrorsAPI="https://packages.cachyos.org/api/v1/mirrors"
    jsonExtract=$(curl -s "$mirrorsAPI" | jq -r '.mirrors[] | .overall_status + "\t\t" + .url')
    if [ -n "${jsonExtract}" ]; then
        systemMirrorsListing=$(awk -F' = ' '/^Server/ {sub(/\/repo\/.*/, "/repo/", $2); print $2; count++; if (count == 10) exit}' /etc/pacman.d/cachyos-mirrorlist)
        grep -F -f <(echo "$systemMirrorsListing") <<< "$jsonExtract"
    else
        printf "\e[31mERROR:\e[0m Unable to extract or parse json.\n"
    fi
}

# FUNCTION: get_lastsync_cachyosmirrors()
# Use the top 5 mirrors and check the last updated timestamp for znver4 repos
get_lastsync_cachyosmirrors() {
    local mirrorsAPI systemMirrorsListing jsonExtract

    mirrorsAPI="https://packages.cachyos.org/api/v1/mirrors"
    # only get healthy mirrors
    jsonExtract=$(curl -s "$mirrorsAPI" |
        jq -r '
        .mirrors[]
        | select(.overall_status == "healthy")
        | . as $mirror
        | [$mirror.checks[]
            | select((.path | contains("-v3") or contains("-v4")) | not)
            | " \t\(.last_updated | fromdate | localtime | strftime("%d-%m-%Y %H:%M:%S"))\t\(.path)"
            ] as $lines
        | select($lines | length > 0)
        | "\($mirror.url)\n\($lines | join("\n"))"
        '
    )
    if [ -n "${jsonExtract-}" ]; then
        systemMirrorsListing=$(awk -F' = ' '/^Server/ {sub(/\/repo\/.*/, "/repo/", $2); print $2; count++; if (count == 5) exit}' /etc/pacman.d/cachyos-mirrorlist)
        grep -F -A 4 --no-group-separator -f <(echo "$systemMirrorsListing") <<< "$jsonExtract"
    else
        printf "\e[31mERROR:\e[0m Unable to extract or parse json.\n"
    fi
}

# FUNCTION: print_usage()
# Print a list of accepted cmd line arguement options
print_usage() {
    cat << EOF
    Usage: $0 [-c] [-m] [-p] [-u]
    -c   Check for new updates
    -m   Check CachyOS mirrors for healthy status (use -M instead for last sync of repos)
    -p   List all pkgs upgraded today
    -u   Update the CSV file for pkgs upgraded today
    NOTE: To view the CSV file use
    'column -s, -t Documents/_pacmanpkgs.csv | less'
EOF
}


# MAIN
# script starts here:
main() {
    do_checkupdate=false
    do_backups=false
    do_upgraded_packages=false
    do_print_todays=false
    do_cachy_mirror_check=false
    do_cachy_mirror_lastupdated=false

    # Parse options
    while getopts ":cbmMpu" opt; do
        case $opt in
            c) do_checkupdate=true ;;
            b) do_backups=true ;;
            m) do_cachy_mirror_check=true ;;
            M) do_cachy_mirror_lastupdated=true ;;
            p) do_print_todays=true ;;
            u) do_upgraded_packages=true ;;
            \?) echo "Invalid option: -$OPTARG" >&2; exit 1 ;;
        esac
    done

    # Execute requested options
    $do_checkupdate && check_for_updates
    $do_upgraded_packages && sync_and_update_csv
    $do_print_todays && print_todays_updates
    $do_cachy_mirror_check && check_cachyosmirrors
    $do_cachy_mirror_lastupdated && get_lastsync_cachyosmirrors

    # If no flags provided, show usage
    if ! $do_backups && ! $do_checkupdate && ! $do_upgraded_packages && ! $do_print_todays && ! $$do_cachy_mirror_check && ! $do_cachy_mirror_lastupdated; then
        print_usage
    fi
}
main "$@"
