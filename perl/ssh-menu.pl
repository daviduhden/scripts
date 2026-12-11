#!/usr/bin/env perl

# Launch SSH from an interactive menu of known hosts and saved aliases.
# Preserve explicit ports, remember the last username and rank hosts by
# usage. The menu also supports editing aliases and removing host entries.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

use 5.010_001;
use strict;
use warnings;
use Cwd        qw(abs_path);
use Fcntl      qw(LOCK_EX O_CREAT O_RDWR);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempfile);

sub is_windows { return $^O eq 'MSWin32'; }
sub is_openbsd { return $^O eq 'openbsd'; }

# Emit an informational message to stdout.
sub logi { return print "[INFO] $_[0]\n"; }
sub logw { return print STDERR "[WARN] $_[0]\n"; }
sub loge { return print STDERR "[ERROR] $_[0]\n"; }

sub die_tool {
    my ($msg) = @_;
    loge($msg);
    exit 1;
}

sub require_cmd {
    my ($cmd) = @_;
    return if defined $cmd && length $cmd && find_in_path($cmd);
    return die_tool("Required command '$cmd' not found in PATH.");
}

# Return the user's home directory.  HOME wins on Unix; USERPROFILE is the
# Windows fallback used by native Perl.
sub home_dir {
    return $ENV{HOME} if defined $ENV{HOME} && length $ENV{HOME};
    return $ENV{USERPROFILE}
      if defined $ENV{USERPROFILE} && length $ENV{USERPROFILE};
    return die_tool(
        "Cannot determine home: " . "neither HOME nor USERPROFILE is set." );
}

my $home        = home_dir();
my $known_hosts = $ENV{SSH_MENU_KNOWN_HOSTS} // "$home/.ssh/known_hosts";
my $freq_file = $ENV{SSH_MENU_FREQ_FILE} // "$home/.cache/ssh-menu/frequencies";
my $alias_file = $ENV{SSH_MENU_ALIAS_FILE} // "$home/.cache/ssh-menu/aliases";
my $last_user_file = $ENV{SSH_MENU_LAST_USER_FILE}
  // "$home/.cache/ssh-menu/last-user";

my @entries;
my %seen;
my $hashed_count;
my %freq;
my $freq_file_exists;
my %alias;
my %last_user;

########################
# 0. Small helper bits #
########################

# Return the parent directory of a path without resolving symlinks.  Returns
# undef for an empty path or a path with no file component.
sub parent_dir {
    my ($path) = @_;
    return unless defined $path && length $path;
    my ( $vol, $dirs, $file ) = File::Spec->splitpath($path);
    return unless length $file;
    $dirs =~ s{[\\/]\z}{} if length $dirs;
    return File::Spec->catpath( $vol, $dirs );
}

# Build the stable state key for a host.  The literal "default" distinguishes
# the standard SSH port from an explicitly configured port.
sub entry_key {
    my ( $host, $port ) = @_;
    return join ':', $host, ( $port || 'default' );
}

# Small PATH search for ksshaskpass (no extra modules needed)
sub find_in_path {
    my ($prog) = @_;
    my $sep = is_windows() ? ';' : ':';
    for my $dir ( split /\Q$sep\E/, $ENV{PATH} || '' ) {
        next unless length $dir;
        my $full = File::Spec->catfile( $dir, $prog );
        return $full if -x $full;
        if ( is_windows() ) {
            my $full_exe = "$full.exe";
            return $full_exe if -x $full_exe;
        }
    }
    return;
}

##########################
# 1. Setup and validation #
##########################

sub ensure_known_hosts_exists {
    if ( !-f $known_hosts ) {
        die_tool("$known_hosts not found.");
    }
}

# Point SSH_ASKPASS at ksshaskpass when available so ssh can use a graphical
# passphrase prompt.  Missing ksshaskpass is non-fatal.
sub setup_ssh_askpass {
    my $ksshaskpass = find_in_path('ksshaskpass');

    if ($ksshaskpass) {
        $ENV{SSH_ASKPASS}         = $ksshaskpass;
        $ENV{SSH_ASKPASS_REQUIRE} = 'prefer';
    }
    else {
        logw('ksshaskpass not found in PATH; no SSH_ASKPASS');
    }
}

sub setup_openbsd_sandbox {
    return unless is_openbsd();

    # Unveil PATH for exec, and state/cache dirs for read/write.
    my @path_dirs = grep { defined $_ && length $_ }
      split /:/, ( $ENV{PATH} || '' );
    my @rw_dirs;
    my $known_hosts_dir = parent_dir($known_hosts);
    my $freq_dir        = parent_dir($freq_file);
    my $alias_dir       = parent_dir($alias_file);
    my $last_user_dir   = parent_dir($last_user_file);

    push @rw_dirs, $known_hosts_dir if defined $known_hosts_dir;
    push @rw_dirs, $freq_dir        if defined $freq_dir;
    push @rw_dirs, $alias_dir       if defined $alias_dir;
    push @rw_dirs, $last_user_dir   if defined $last_user_dir;

    my %uniq;
    @rw_dirs =
      grep { defined $_ && length $_ && !$uniq{$_}++ } @rw_dirs;

    eval {
        require OpenBSD::Unveil;

        # The binding returns false and sets $! on failure; collect failures
        # instead of silently running with an incomplete veil.
        # See OpenBSD::Unveil(3p).
        my @uv_failed;
        for my $dir (@path_dirs) {
            next unless -d $dir;
            next if OpenBSD::Unveil::unveil( $dir, 'rx' );
            push @uv_failed, "$dir (rx)";
        }

        # unveil(2) requires every directory in the path to exist. For a state
        # directory that has not been created yet, unveil the nearest existing
        # ancestor so the program can still create it.
        for my $dir (@rw_dirs) {
            my $target = $dir;
            my $ok     = 0;
            while (1) {
                if ( OpenBSD::Unveil::unveil( $target, 'rwc' ) ) {
                    $ok = 1;
                    last;
                }
                my $parent = parent_dir($target);
                last
                  if !defined $parent
                  || !length $parent
                  || $parent eq $target;
                $target = $parent;
            }
            push @uv_failed, "$dir (rwc)" unless $ok;
        }

        OpenBSD::Unveil::unveil()
          or die "unveil lock failed: $!";

        # SSH and its helpers need to execute. Keep unveil for this parent
        # without installing a syscall ceiling that would prevent execve.

        die 'unveil failed for: ' . join( ', ', @uv_failed ) . "\n"
          if @uv_failed;
        1;
    } or do {
        logw("OpenBSD unveil setup failed: $@");
    };
}

########################
# 2. State persistence #
########################

# Publish a prepared state file. If Windows cannot rename it over the
# destination, keep the old file aside until the replacement succeeds.
sub replace_state_file {
    my ( $path, $tmp ) = @_;

    return 1 if rename $tmp, $path;

    # Use a unique recovery copy: never delete an unrelated .bak file.
    if ( is_windows() && -e $path ) {
        my $dir = parent_dir($path);
        $dir = '.' unless defined $dir && length $dir;
        my ( $backup_fh, $backup ) =
          tempfile( 'ssh-menu-backup.XXXXXX', DIR => $dir, UNLINK => 0 );
        return 0 unless close $backup_fh;
        return 0 unless unlink $backup;
        if ( rename $path, $backup ) {
            if ( rename $tmp, $path ) {
                logw("Could not remove recovery copy $backup: $!")
                  unless unlink $backup;
                return 1;
            }
            my $install_error = $!;
            if ( !rename $backup, $path ) {
                logw("Could not restore $path; recovery copy: $backup ($!)");
            }
            unlink $tmp;
            $! = $install_error;
            return 0;
        }
    }

    unlink $tmp;
    return 0;
}

# Write lines to a state file through a same-directory temporary file.  The
# original mode is preserved; write failures are warnings, not fatal errors.
sub write_state_file {
    my ( $path, $lines_ref ) = @_;
    my $dir = parent_dir($path);
    $dir = '.' unless defined $dir && length $dir;
    make_path($dir) if $dir ne '.';

    my ( $fh, $tmp ) = tempfile( 'ssh-menu.XXXXXX', DIR => $dir, UNLINK => 0 );
    if ( !$fh ) {
        logw("Could not create a temporary file in $dir: $!");
        return;
    }

    my $written     = print {$fh} @{$lines_ref};
    my $write_error = $!;
    my $closed      = close $fh;
    if ( !$written || !$closed ) {
        local $! = $written ? $! : $write_error;
        logw("Could not write $path: $!");
        unlink $tmp;
        return;
    }

    if ( my @st = stat($path) ) {
        if ( !chmod( $st[2] & oct(7777), $tmp ) ) {
            logw("Could not preserve permissions for $path: $!");
            unlink $tmp;
            return;
        }
    }
    if ( !replace_state_file( $path, $tmp ) ) {
        logw("Could not replace $path: $!");
        return;
    }
    return 1;
}

# Read the state format used by all preference files. A read failure must
# abort an edit rather than overwrite entries that could not be loaded.
sub read_preferences {
    my ( $path, $counts ) = @_;
    my %values;
    return \%values unless -e $path || -l $path;
    die "refusing a non-regular preference file: $path\n"
      if -l $path || !-f $path;
    open my $fh, '<', $path or die "cannot read $path: $!\n";
    local $! = 0;
    while ( my $line = <$fh> ) {
        chomp $line;
        my ( $key, $value ) = split /\s+/, $line, 2;
        next unless defined $key && defined $value;
        next if $counts && $value !~ /\A[0-9]+\z/;
        $values{$key} = $value;
    }
    my $read_error = $!;
    close $fh or die "cannot close $path: $!\n";
    die "cannot finish reading $path: $read_error\n" if $read_error;
    return \%values;
}

# All writers lock the stable sibling, reread current state, and merge a
# single change before replacing the data file. Locking the data file itself
# would leave later writers locking a different inode after replacement.
sub edit_preferences {
    my ( $path, $state, $counts, $edit ) = @_;
    my $ok = eval {
        my $dir = parent_dir($path);
        make_path($dir) if defined $dir && length $dir && $dir ne '.';
        my $lock_path = "$path.lock";
        die "refusing a symlink preference lock: $lock_path\n" if -l $lock_path;
        sysopen my $lock, $lock_path, O_CREAT | O_RDWR, oct('600')
          or die "cannot open preference lock: $!\n";
        flock $lock, LOCK_EX or die "cannot lock preferences: $!\n";
        my $latest = read_preferences( $path, $counts );
        if ( $edit->($latest) ) {
            my @lines = map { "$_ $latest->{$_}\n" } sort keys %$latest;
            die "cannot save preferences: $path\n"
              unless write_state_file( $path, \@lines );
        }
        %$state = %$latest;
        1;
    };
    logw("Could not update preferences: $@") unless $ok;
    return $ok;
}

sub load_preferences {
    my ( $path, $state, $counts ) = @_;
    my $values = eval { read_preferences( $path, $counts ) };
    if ( !$values ) {
        logw("Could not load preferences: $@");
        return;
    }
    %$state = %$values;
}

sub reset_state {
    @entries          = ();
    %seen             = ();
    $hashed_count     = 0;
    %freq             = ();
    %alias            = ();
    %last_user        = ();
    $freq_file_exists = -f $freq_file ? 1 : 0;
}

# Reset and reload every optional state file before rebuilding the host list.
sub load_state_from_disk {
    reset_state();
    load_preferences( $freq_file,  \%freq,  1 );
    load_preferences( $alias_file, \%alias, 0 );
    return load_preferences( $last_user_file, \%last_user, 0 );
}

###########################
# 3. known_hosts handling #
###########################

# Build the menu label, including nonprimary names, a custom port and an
# optional user-defined alias.
sub build_display {
    my ( $host, $port, $parts_ref, $alias_name ) = @_;

    my $display;
    if ( @{$parts_ref} > 1 ) {
        my @aliases   = @{$parts_ref}[ 1 .. $#{$parts_ref} ];
        my $alias_str = join ', ', @aliases;
        if ($port) {
            $display = "$host (port $port; aliases: $alias_str)";
        }
        else {
            $display = "$host (aliases: $alias_str)";
        }
    }
    else {
        if ($port) {
            $display = "$host (port $port)";
        }
        else {
            $display = $host;
        }
    }

    if ( defined $alias_name && length $alias_name ) {
        $display = "$alias_name -> $display";
    }

    return terminal_text($display);
}

sub terminal_text {
    my ($value) = @_;
    $value =~ s/([\x00-\x1f\x7f])/sprintf '\\x%02X', ord($1)/ge;
    return $value;
}

# Parse plain known_hosts entries into connectable hosts.  Comments, hashed
# lines, trust markers, wildcards and negations are ignored because they do not
# name a single host that can be selected unambiguously.
sub parse_known_hosts {
    open my $fh, '<', $known_hosts
      or die_tool("cannot open $known_hosts: $!");

    while ( my $line = <$fh> ) {
        chomp $line;
        next if $line =~ /^\s*$/;
        next if $line =~ /^\s*#/;

        if ( $line =~ /^\s*\|/ ) {

            # Hashed known_hosts entries cannot be decoded.
            $hashed_count++;
            next;
        }

        # Marker lines (@cert-authority ..., @revoked ...) define
        # trust/revocations, not connectable hosts; skip them.
        next if $line =~ /^\s*@/;

        my ( $field, $rest ) = split ' ', $line, 2;
        next unless defined $field && length $field;

        # Require a key type (a bare host token is not a valid entry).
        next unless defined $rest && $rest =~ /\S/;

        my @parts =
          grep { defined $_ && length $_ && $_ !~ /^\s*#/ && $_ !~ /^\s*\|/ }
          split /,/, $field;

        next unless @parts;

        my $primary = $parts[0];

        # Host patterns (wildcards) and negations are not connectable hosts.
        next if $primary =~ /^!/ || $primary =~ /[*?]/;

        my $host = $primary;
        my $port = '';

        if ( $host =~ /^\[(.+)\]:(\d+)$/ ) {
            $host = $1;
            $port = $2;
        }

        my $key = entry_key( $host, $port );
        next if $seen{$key}++;

        my $display = build_display( $host, $port, \@parts, $alias{$key} );

        push @entries,
          {
            host    => $host,
            port    => $port,
            display => $display,
            freq    => $freq{$key} // 0,
          };
    }
    close $fh;
}

# Drop frequency, alias and last-user entries whose host no longer appears in
# known_hosts, then rewrite only the files that changed.
sub prune_stale_data {
    my %valid = map { entry_key( $_->{host}, $_->{port} ) => 1 } @entries;
    for my $preference (
        [ $freq_file,      \%freq,      1 ],
        [ $alias_file,     \%alias,     0 ],
        [ $last_user_file, \%last_user, 0 ]
      )
    {
        my ( $path, $state, $counts ) = @$preference;
        my @stale = grep { !$valid{$_} } keys %$state;
        next unless @stale;
        edit_preferences(
            $path, $state, $counts,
            sub {
                my ($latest) = @_;
                my $changed = 0;
                for my $key (@stale) {
                    next
                      unless exists $latest->{$key}
                      && $latest->{$key} eq $state->{$key};
                    delete $latest->{$key};
                    $changed = 1;
                }
                return $changed;
            }
        );
    }
}

# Fail with a specific explanation when known_hosts contains no connectable
# hosts, including the common hashed-only case.
sub ensure_entries_present {
    if ( !@entries ) {
        if ( $hashed_count > 0 ) {
            die_tool( "No valid plain hosts in $known_hosts.\n"
                  . "Your known_hosts contains only hashed entries.\n"
                  . "Cannot recover hostnames from hashed lines.\n"
                  . "Keep a non-hashed file (~/.ssh/known_hosts.menu)\n"
                  . "for use with this menu script." );
        }
        else {
            die_tool("No valid hosts found in $known_hosts.");
        }
    }
}

# Sort menu entries by descending usage when frequency data exists, otherwise
# alphabetically by their displayed label.
sub sort_entries {
    if ($freq_file_exists) {
        @entries = sort {
                 ( $b->{freq} <=> $a->{freq} )
              || ( lc $a->{display} cmp lc $b->{display} )
        } @entries;
    }
    else {
        @entries =
          sort { lc $a->{display} cmp lc $b->{display} } @entries;
    }
}

# Reload state and re-read known_hosts. Used at startup and after a mutating
# menu action so the menu never offers stale/removed hosts.
sub refresh_entries {
    load_state_from_disk();
    parse_known_hosts();
    ensure_entries_present();
    prune_stale_data();
    return sort_entries();
}

###################
# 4. Menu actions #
###################

# Prompt for a host and a custom alias, then persist the alias.  The host list
# is unchanged; the caller refreshes labels after this returns.
sub add_alias_menu {
    if ( !@entries ) {
        logw('No entries available to alias.');
        return;
    }

    logi('Add custom name (alias) for a host');
    for my $i ( 0 .. $#entries ) {
        printf "  %2d) %s\n", $i + 1, $entries[$i]{display};
    }
    printf "  %2d) Cancel\n\n", scalar(@entries) + 1;

    while (1) {
        print "Alias which entry [1-", scalar(@entries) + 1,
          "] (q to cancel): ";
        my $input = <STDIN>;
        defined $input or die_tool('Input closed.');
        chomp $input;

        return if $input =~ /^[qQ]$/;
        next   if $input !~ /^\d+$/;
        my $num = int($input);
        if ( $num == scalar(@entries) + 1 ) {
            return;
        }
        next if $num < 1 || $num > scalar(@entries);

        my $idx  = $num - 1;
        my $host = $entries[$idx]{host};
        my $port = $entries[$idx]{port};
        my $key  = join ':', $host, ( $port || 'default' );

        print "Enter custom name (alias) for $host"
          . ( $port ? " (port $port)" : '' )
          . " [blank to cancel]: ";
        my $alias_val = <STDIN> // '';
        chomp $alias_val;
        return if $alias_val !~ /\S/;

        if (
            edit_preferences(
                $alias_file,
                \%alias,
                0,
                sub {
                    $_[0]{$key} = $alias_val;
                    return 1;
                }
            )
          )
        {
            logi('Alias saved. List refreshed.');
        }
        return;
    }
}

# Remove one host from known_hosts while preserving comments, markers, hashed
# lines and unrelated names on the same line.  The file is replaced atomically,
# preserving permissions and writing through a symlink to its target.
sub remove_known_host_entry {
    my ( $host, $port ) = @_;
    return 0   unless defined $host && length $host;
    $port = '' unless defined $port;

    # Keep every line that is not the requested plain host entry. Comments,
    # marker lines (@cert-authority, @revoked) and hashed entries are left
    # untouched.
    my @kept;
    my $removed    = 0;
    my @link_state = lstat $known_hosts;
    my $fh;
    if ( !open $fh, '<', $known_hosts ) {
        logw("Could not read $known_hosts: $!");
        return 0;
    }
    my @source_state = stat $fh;
    local $! = 0;
    while ( my $line = <$fh> ) {
        my $probe = $line;
        my ($eol) = $probe =~ /(\r?\n)\z/;
        $probe =~ s/\r?\n\z//;
        my $matches = 0;
        my $rewrite;
        if ( $probe !~ /^\s*(?:#|\||@)/ && $probe =~ /\S/ ) {
            my ( $field, $rest ) = split ' ', $probe, 2;
            if ( defined $field && length $field && defined $rest ) {
                my @remain;
                for my $cand ( split /,/, $field, -1 ) {
                    my ( $h, $p ) = ( $cand, '' );
                    if ( $h =~ /^\[(.+)\]:(\d+)$/ ) { $h = $1; $p = $2; }
                    if ( $h eq $host && $p eq $port ) {
                        $matches = 1;
                        next;
                    }
                    push @remain, $cand;
                }

                # Keep the line (and its key) when other names remain.
                if ( $matches && @remain ) {
                    $rewrite = join( ',', @remain ) . ' ' . $rest;
                    $rewrite .= $eol if defined $eol;
                }
            }
        }
        if ($matches) { $removed++; next unless defined $rewrite; }
        push @kept, defined $rewrite ? $rewrite : $line;
    }
    my $read_error = $!;
    if ( !close($fh) || $read_error || !@source_state ) {
        logw("Could not finish reading $known_hosts");
        return 0;
    }

    return 0 unless $removed;

    # Replace the target atomically, preserving its permission bits. If
    # known_hosts is a symlink, write through to its target so the link is
    # not silently replaced by a regular file.
    my $target = $known_hosts;
    if ( -l $known_hosts ) {
        my $resolved = readlink $known_hosts;
        if ( defined $resolved && length $resolved ) {
            if ( !File::Spec->file_name_is_absolute($resolved) ) {
                my $link_dir = parent_dir($known_hosts);
                $link_dir = '.' unless defined $link_dir && length $link_dir;
                $resolved = File::Spec->catfile( $link_dir, $resolved );
            }
            my $final = abs_path($resolved);
            $target = defined $final && length $final ? $final : $resolved;
        }
    }
    my $dir = parent_dir($target);
    $dir = '.' unless defined $dir && length $dir;

    my ( $tfh, $tmp ) =
      tempfile( 'known_hosts.XXXXXX', DIR => $dir, UNLINK => 0 );
    if ( !$tfh ) {
        logw("Could not create a temporary file in $dir: $!");
        return 0;
    }
    my $write_ok = print {$tfh} @kept;
    my $close_ok = close $tfh;
    if ( !$write_ok || !$close_ok ) {
        logw("Could not write temporary known_hosts file: $!");
        unlink $tmp;
        return 0;
    }

    if ( my @st = stat($target) ) {
        if ( !chmod( $st[2] & oct(7777), $tmp ) ) {
            logw("Could not preserve permissions for $target: $!");
            unlink $tmp;
            return 0;
        }
    }
    my @current_link = lstat $known_hosts;
    my @current      = stat $target;
    my @fields       = $^O eq 'MSWin32' ? ( 2, 7, 9 ) : ( 0, 1, 2, 7, 9, 10 );
    if (
           !@link_state
        || !@current_link
        || !@current
        || grep {
                 $source_state[$_] != $current[$_]
              || $link_state[$_] != $current_link[$_]
        } @fields
      )
    {
        logw("Known hosts changed while being read: $known_hosts");
        unlink $tmp;
        return 0;
    }
    if ( !replace_state_file( $target, $tmp ) ) {
        logw("Could not replace $target: $!");
        return 0;
    }
    return $removed;
}

# Menu wrapper for deleting a host: select, confirm, remove, then let the caller
# refresh the list.
sub manage_known_hosts_menu {
    if ( !@entries ) {
        logw('No entries available to delete.');
        return;
    }

    logi('Delete a host from known_hosts');
    for my $i ( 0 .. $#entries ) {
        printf "  %2d) %s\n", $i + 1, $entries[$i]{display};
    }
    printf "  %2d) Cancel\n\n", scalar(@entries) + 1;

    while (1) {
        print "Delete which entry [1-",
          scalar(@entries) + 1, "] (q to cancel): ";
        my $input = <STDIN>;
        defined $input or die_tool('Input closed.');
        chomp $input;

        return if $input =~ /^[qQ]$/;
        next   if $input !~ /^\d+$/;
        my $num = int($input);
        return if $num == scalar(@entries) + 1;
        next   if $num < 1 || $num > scalar(@entries);

        my $idx  = $num - 1;
        my $host = $entries[$idx]{host};
        my $port = $entries[$idx]{port};

        print "Delete $host"
          . ( $port ? " (port $port)" : '' )
          . " from $known_hosts? [y/N]: ";
        my $confirm = <STDIN>;
        defined $confirm or die_tool('Input closed.');
        chomp $confirm;
        return if $confirm !~ /^[yY]/;

        my $removed = remove_known_host_entry( $host, $port );
        if ($removed) {
            logi("Removed $removed line(s) for $host from $known_hosts.");
        }
        else {
            logw("No matching line found for $host in $known_hosts.");
        }
        logi('List refreshed.');
        return;
    }
}

# Print the numbered host list and the management actions below it.
sub print_entry_menu {
    logi("Select a server to connect to:");
    print "\n";
    for my $i ( 0 .. $#entries ) {
        printf "  %2d) %s\n", $i + 1, $entries[$i]{display};
    }
    printf "  %2d) Manage known_hosts (delete)\n", scalar(@entries) + 1;
    printf "  %2d) Add custom name (alias)\n",     scalar(@entries) + 2;
    return printf "  %2d) Quit\n\n", scalar(@entries) + 3;
}

# Repeatedly prompt until a host is selected or the user quits.  Management
# actions return here through refresh_entries() so the menu never shows stale
# host data.
sub select_entry_menu {

    # Returns the selected entry index after handling menu actions.
    print_entry_menu();

    my $selected_idx;
    while (1) {
        print "Choice [1-", scalar(@entries) + 3, "]: ";
        my $input = <STDIN>;
        defined $input or die_tool("Input closed.");
        chomp $input;
        if ( $input =~ /^[qQ]$/ ) {
            logi("Exiting.");
            exit 0;
        }

        next if $input !~ /^\d+$/;

        my $num = int($input);

        if ( $num == scalar(@entries) + 3 ) {
            logi("Exiting.");
            exit 0;
        }

        if ( $num == scalar(@entries) + 1 ) {
            manage_known_hosts_menu();
            refresh_entries();
            print_entry_menu();
            next;
        }

        if ( $num == scalar(@entries) + 2 ) {
            add_alias_menu();
            refresh_entries();
            print_entry_menu();
            next;
        }

        if ( $num >= 1 && $num <= scalar(@entries) ) {
            $selected_idx = $num - 1;
            last;
        }

        logw("Invalid option. Please try again.");
    }

    return $selected_idx;
}

#####################
# 5. SSH connection #
#####################

# Ask for the SSH user, defaulting to the remembered per-host value, then
# SSH_MENU_USER, then the platform account name.  A blank answer accepts the
# default; there is no silent fallback when no default exists.
sub question_ssh_user {
    my ($selected_key) = @_;
    my $per_host_user =
      defined $selected_key ? $last_user{$selected_key} : undef;
    my $default_user =
         $per_host_user
      || $ENV{SSH_MENU_USER}
      || $ENV{USER}
      || $ENV{USERNAME}
      || '';

    print "SSH user"
      . (
        length $default_user
        ? ' [' . terminal_text($default_user) . ']'
        : ''
      ) . ": ";
    my $ssh_user = <STDIN>;
    defined $ssh_user or die_tool("Input closed.");
    chomp $ssh_user;
    $ssh_user =~ s/^\s+|\s+$//g;

    if ( !length $ssh_user ) {
        if ( length $default_user ) {
            $ssh_user = $default_user;
        }
        else {
            die_tool("Empty user. Aborting.");
        }
    }

    return $ssh_user;
}

# Keep the login and host in separate SSH arguments.
sub build_ssh_command {
    my ( $ssh_path, $ssh_user, $selected_host, $selected_port ) = @_;
    die_tool('Invalid SSH user name.')
      unless defined $ssh_user
      && $ssh_user =~ /\A[A-Za-z0-9._][A-Za-z0-9._-]*\z/;
    die_tool('Invalid SSH host.')
      unless defined $selected_host
      && $selected_host =~ /\A[A-Za-z0-9_:][A-Za-z0-9._:%-]*\z/;
    die_tool('Invalid SSH port.')
      if length( $selected_port // '' )
      && ( $selected_port !~ /\A[0-9]{1,5}\z/
        || $selected_port < 1
        || $selected_port > 65535 );
    my @cmd = ( $ssh_path, '-l', $ssh_user );
    push @cmd, '-p', $selected_port if length( $selected_port // '' );
    push @cmd, '--', $selected_host;
    logi(   "Connecting to $ssh_user\@$selected_host"
          . ( $selected_port ? " (port $selected_port)" : '' )
          . '...' );
    return @cmd;
}

# Increment and persist the usage count for a host.  Persistence failure is only
# a warning; the connection itself must still proceed.
sub update_frequency {
    my ($selected_key) = @_;
    edit_preferences(
        $freq_file,
        \%freq,
        1,
        sub {
            my ($latest) = @_;
            $latest->{$selected_key} = ( $latest->{$selected_key} // 0 ) + 1;
            return 1;
        }
    );
}

# Reorder only signatures enabled for this destination by the SSH client.
sub signature_options {
    my ( $program, @args ) = @_;
    open my $config, '-|', $program, '-G', '-T', @args or return;
    my @options;
    while (<$config>) {
        next
          unless
/\A(hostkeyalgorithms|pubkeyacceptedalgorithms|pubkeyacceptedkeytypes)\s+(\S+)\s*\z/;
        my ( $option, $list ) = ( $1, $2 );
        my @enabled   = split /,/, $list;
        my %enabled   = map  { $_ => 1 } @enabled;
        my @preferred = grep { delete $enabled{$_} }
          qw(ssh-mldsa44-ed25519 ecdsa-sha2-nistp384);
        next unless @preferred;
        my $ordered = join ',', @preferred, grep { $enabled{$_} } @enabled;
        push @options, '-o', "$option=$ordered" if $ordered ne $list;
    }
    return unless close $config;
    return @options;
}

# Replace the launcher with ssh on Unix.  Windows Perl does not wait for exec,
# so the Windows branch quotes argv[0], runs the child synchronously and
# forwards its exit status.
sub exec_ssh_command {
    my @cmd     = @_;
    my $program = $cmd[0];
    splice @cmd, 1, 0, signature_options(@cmd);

    # Win32 Perl serializes argv into a command line without quoting argv[0].
    # An SSH path under Program Files would otherwise become extra arguments.
    # Keep the executable path separate from its Windows-only quoted argv[0].
    if ( is_windows() ) {
        $cmd[0] = qq{"$program"};

        # Win32 exec does not wait for the child; keep the terminal attached
        # and propagate SSH's exit status instead of returning immediately.
        my $status = system {$program} @cmd;
        die_tool("Failed to launch ssh: $!") if $status == -1;
        exit( $status >> 8 );
    }
    exec {$program} @cmd or die_tool("Failed to exec ssh: $!");
}

# Program entry point: validate dependencies, configure askpass and the
# optional OpenBSD sandbox, load/refresh state, let the user select a host, ask
# for the SSH user, record usage, and replace the process with ssh.
sub main {

    require_cmd('ssh');
    my $ssh_path = find_in_path('ssh');

    ensure_known_hosts_exists();
    setup_ssh_askpass();
    setup_openbsd_sandbox();

    # Loads state, parses known_hosts, validates before pruning, then sorts.
    refresh_entries();

    logw("Skipped $hashed_count hashed known_hosts entries.")
      if $hashed_count > 0;

    my $selected_idx     = select_entry_menu();
    my $selected_host    = $entries[$selected_idx]{host};
    my $selected_port    = $entries[$selected_idx]{port};
    my $selected_display = $entries[$selected_idx]{display};
    my $selected_key     = entry_key( $selected_host, $selected_port );

    logi("Selected server: $selected_display");

    my $ssh_user = question_ssh_user($selected_key);
    my @cmd =
      build_ssh_command( $ssh_path, $ssh_user, $selected_host, $selected_port );

    edit_preferences(
        $last_user_file,
        \%last_user,
        0,
        sub {
            $_[0]{$selected_key} = $ssh_user;
            return 1;
        }
    );
    update_frequency($selected_key);
    return exec_ssh_command(@cmd);
}

main() unless caller;

__END__

=head1 NAME

ssh-menu.pl - interactive SSH launcher built from F<~/.ssh/known_hosts>

=head1 SYNOPSIS

  perl ssh-menu.pl

  SSH_MENU_KNOWN_HOSTS=~/.ssh/known_hosts.menu perl ssh-menu.pl

=head1 DESCRIPTION

B<ssh-menu.pl> reads an OpenSSH F<known_hosts> file, lists the hosts it
contains and lets you pick one to connect to with C<ssh>. It is fully
interactive and takes no command-line options.

Plain host lines are used; marker lines (C<@cert-authority>, C<@revoked>) and
hashed entries (C<|1|...>) are ignored because they do not name a connectable
host. Duplicate host/port pairs are collapsed.

For every host it can remember a custom alias and the last SSH user, and it
tracks how often each host is used so that recurrent hosts move to the top of
the menu. Aliases, frequencies and last users are stored under F<~/.cache/ssh-menu/>.

When L<ksshaskpass> is found in C<PATH>, C<SSH_ASKPASS> and
C<SSH_ASKPASS_REQUIRE> are exported so C<ssh> can use a graphical passphrase
prompt.

=head1 ENVIRONMENT

=over 4

=item B<SSH_MENU_KNOWN_HOSTS>

Path to the F<known_hosts> file to read. Default: F<~/.ssh/known_hosts>.

=item B<SSH_MENU_FREQ_FILE>

Frequency database. Default: F<~/.cache/ssh-menu/frequencies>.

=item B<SSH_MENU_ALIAS_FILE>

Alias database. Default: F<~/.cache/ssh-menu/aliases>.

=item B<SSH_MENU_LAST_USER_FILE>

Last-used SSH user per host. Default: F<~/.cache/ssh-menu/last-user>.

=item B<SSH_MENU_USER>

Default SSH user offered when neither a remembered user nor C<USER> is set.

=item B<SSH_ASKPASS>, B<SSH_ASKPASS_REQUIRE>

Set automatically for C<ssh> when L<ksshaskpass> is available.

=item B<HOME>

Used to locate the default files; on Windows, C<USERPROFILE> is used instead.

=back

=head1 FILES

=over 4

=item F<~/.ssh/known_hosts>

Source of the host list.

=item F<~/.cache/ssh-menu/frequencies>

C<host:port count> lines (C<default> is used when there is no port).

=item F<~/.cache/ssh-menu/aliases>

C<host:port alias> lines.

=item F<~/.cache/ssh-menu/last-user>

C<host:port user> lines.

=back

=head1 MENU

The menu lists numbered hosts followed by three action entries:

  N+1) Manage known_hosts (delete)
  N+2) Add custom name (alias)
  N+3) Quit

Entering a number selects that server. Entering C<q> at a selection prompt
quits; the SSH-user and alias text prompts treat it as literal input.
Deleting an entry asks for confirmation (C<y>) and rewrites the
F<known_hosts> file atomically, preserving its permissions and keeping
comments, markers and hashed lines.

=head1 SSH

Once a host is chosen, the program asks for the SSH user (pre-filled with the
remembered user, then C<SSH_MENU_USER>, then C<USER>/C<USERNAME>) and launches:

  ssh [-p PORT] USER@HOST

For host keys and public-key authentication, the launcher reads the effective
SSH configuration with C<ssh -G>. It puts C<ssh-mldsa44-ed25519> first and
C<ecdsa-sha2-nistp384> second when enabled for the destination. Other enabled
algorithms retain their relative order.

=head1 OPENBSD SANDBOX

On OpenBSD the program unveils the directories in C<PATH> (read/execute) and
the directories holding its state files (read/write/create), then locks the
veil. The launcher stays unpledged because SSH may execute other programs.
The view restricts this process only: without execpromises the kernel clears
it when SSH is executed. There is no launcher syscall ceiling.
Sandbox setup is best-effort: a failure is reported as a warning and the
program continues.

=head1 EXIT STATUS

  0  quit cleanly from the menu
  1  missing ssh, missing known_hosts, closed input, or another fatal error

When C<ssh> is launched, the process is replaced on Unix. On Windows the
launcher waits for C<ssh> to finish and forwards its exit status.

=head1 DEPENDENCIES

Core modules only: L<File::Path>, L<File::Spec>, L<File::Temp>. The external
C<ssh> client is required. L<ksshaskpass> is optional.

=head1 EXAMPLES

  # Use the default ~/.ssh/known_hosts
  perl ssh-menu.pl

  # Use a dedicated, non-hashed host file
  SSH_MENU_KNOWN_HOSTS=~/.ssh/known_hosts.menu perl ssh-menu.pl

=head1 LIMITATIONS

=over 4

=item * Hashed F<known_hosts> entries cannot be decoded and are skipped (with a
warning); only plain host lines can be listed and deleted.

=item * Aliases, frequencies and last users are keyed by C<host:port>; editing
C<known_hosts> by other means leaves stale keys that are pruned on the next
run.

=item * There is no X11/SSH-agent management: it simply runs C<ssh> with the
selected host and user.

=back

=cut
