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

# FUNCTION: update_the_csv()
# Update the maintained package csv
update_the_csv() {
    local currentdate testing package version_info old_version new_version timestamp

    currentdate="$(date +"%Y-%m-%d")"
    # Extract today's upgrades from pacman.log
    testing=$(awk -v d="$currentdate" '$0 ~ d && /upgraded/{match($0, /\(([^ ]+) -> ([^ ]+)\)/, arr); print $4, arr[2], arr[1], substr($1, 2, length($1) - 2)}' /var/log/pacman.log)
    # example output:
    # linux-cachyos 7.2.7-1 7.2.6-1 2026-09-24T10:12:03+1000
    #       $1        $2       $3              $4

    if [ -n "${testing-}" ]; then
        # Create a copy of CSV file
        temp_file="${PKG_CSV}.tmp"

        # Process each upgraded package from today
        while IFS= read -r log_line; do
            # Extract all fields at once
            read -r package new_version old_version raw_timestamp <<< "$log_line"
            # Remove [] from timestamp and convert to local time format
            timestamp=$(date -d "$raw_timestamp" +"%Y-%m-%d %H:%M:%S")

            # Process the CSV file
            awk -v pkg="$package" -v new_v="$new_version" -v old_v="$old_version" -v ts="$timestamp" \
              '$0 ~ "^" pkg "," { $0 = pkg "," new_v "," old_v "," ts } 1' "$PKG_CSV" > "$temp_file" && \
              mv "$temp_file" "$PKG_CSV"

        done <<< "$testing"

        echo "Updated $PKG_CSV."
    else
        echo "Nothing was upgraded today."
    fi
#    echo "To view, use 'column -s, -t _pacmanpkgs.csv | less'"
}

# FUNCTION: sync_all_to_csv()
# Update the maintained pacakges csv for newly installed packages
sync_all_to_csv() {
    # Check if PKG_CSV exists
    if [ -f "$PKG_CSV" ]; then
        local temp_file="${PKG_CSV}.tmp"

        # Create new CSV with header
        echo "package_name,current_version,prev_version,last_updated" > "$temp_file"

        # Get all installed packages with their versions
        pacman -Q | while read -r package version; do
            # Check if package already exists in CSV
            if grep -q "^${package}," "$PKG_CSV"; then
                # Keep existing entry
                grep "^${package}," "$PKG_CSV" >> "$temp_file"
            else
                # Assuming package was only ever installed and not updated recently
                # Get the install date (use 2>/dev/null to suppress error output if not found)
                install_date=$(date -d "$(pacman -Qi "$package" 2>/dev/null | awk -F': ' '/Install Date/ {print $2}')" "+%Y-%m-%d %H:%M:%S")
                echo "${package},${version},,${install_date}" >> "$temp_file"
            fi
        done

        # Create a backup of original CSV file
        mv "$PKG_CSV" "${PKG_CSV}.bak" && echo "$PKG_CSV backup created."
        # make this the new official CSV file
        mv "$temp_file" "$PKG_CSV" && echo "$PKG_CSV synced with all installed packages."
    else
        echo -e "Create $PKG_CSV and add:\n'package_name,current_version,prev_version,last_updated'\nSave file, then re-run this script with -s flag"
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
    Usage: $0 [-c] [-m] [-p] [-s] [-u]
    -c   Check for new updates
    -m   Check CachyOS mirrors for healthy status (use -M instead for last sync of repos)
    -p   List all pkgs upgraded today
    -s   Sync the CSV file for newly installed or removed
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
    do_installed_packages=false
    do_print_todays=false
    do_cachy_mirror_check=false
    do_cachy_mirror_lastupdated=false

    # Parse options
    while getopts ":cbmMpsu" opt; do
        case $opt in
            c) do_checkupdate=true ;;
            b) do_backups=true ;;
            m) do_cachy_mirror_check=true ;;
            M) do_cachy_mirror_lastupdated=true ;;
            p) do_print_todays=true ;;
            s) do_installed_packages=true ;;
            u) do_upgraded_packages=true ;;
            \?) echo "Invalid option: -$OPTARG" >&2; exit 1 ;;
        esac
    done

    # Execute requested options
    $do_checkupdate && check_for_updates
    $do_installed_packages && sync_all_to_csv
    $do_upgraded_packages && update_the_csv
    $do_print_todays && print_todays_updates
    $do_cachy_mirror_check && check_cachyosmirrors
    $do_cachy_mirror_lastupdated && get_lastsync_cachyosmirrors

    # If no flags provided, show usage
    if ! $do_backups && ! $do_checkupdate && ! $do_installed_packages && ! $do_upgraded_packages && ! $do_print_todays && ! $$do_cachy_mirror_check && ! $do_cachy_mirror_lastupdated; then
        print_usage
    fi
}
main "$@"
