#!/usr/bin/env perl

# test-ssh-menu.pl
# - Regression test for perl/ssh-menu.pl's known_hosts parsing:
#   plain host lines must be listed, marker lines
#   (@cert-authority / @revoked) must not be mistaken for
#   hostnames.
# - Non-interactive: feeds EOF on stdin so the menu is printed
#   and the script exits without connecting anywhere.
# - Usage: ./test-ssh-menu.pl
#   Exit status: 0 if the test passes, 1 otherwise.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

use strict;
use warnings;

use File::Path qw(make_path remove_tree);
use File::Spec;
use File::Temp qw(tempdir tempfile);
use IPC::Open3;

my $fail = 0;

# Record a failed oracle but keep going so one run reports every problem.
# Any failure makes the final exit status 1.
sub fail_test {
    my ($msg) = @_;
    print STDERR "[FAIL] $msg\n";
    return $fail = 1;
}

# Locate perl/ssh-menu.pl relative to this test (one level up). A missing
# target is recorded as a failure rather than dying, so the summary still runs.
my ( $vol, $dirs ) = File::Spec->splitpath( File::Spec->rel2abs($0) );
my $script = File::Spec->catfile( File::Spec->catpath( $vol, $dirs, '' ),
    '..', 'perl', 'ssh-menu.pl' );
-f $script or fail_test("cannot find perl/ssh-menu.pl relative to $0");

# ssh is required by ssh-menu itself; skip when unavailable. PATH is searched
# manually instead of through a shell so the same code works on Windows, where
# the separator is ';' and executables may need .exe.
{
    my $found;
    my $sep = $^O eq 'MSWin32' ? ';' : ':';
    for my $p ( split /\Q$sep\E/, ( $ENV{PATH} || '' ) ) {
        my $cand = File::Spec->catfile( $p, 'ssh' );
        $cand .= '.exe' if $^O eq 'MSWin32' && !-x $cand;
        if ( -x $cand ) { $found = 1; last }
    }
    if ( !$found ) {
        print "[INFO] ssh not found in PATH; skipping\n";
        exit 0;
    }
}

my $tmp = tempdir( 'ssh-menu-test-XXXXXX', TMPDIR => 1, CLEANUP => 1 );

# Minimal known_hosts fixture: a plain host, a comma-separated alias, a
# cert-authority marker, a revoked marker, and a hashed entry. Backslashes
# escape @ so Perl does not treat the markers as arrays.
my $known_hosts = File::Spec->catfile( $tmp, 'known_hosts' );
open my $kh, '>', $known_hosts or fail_test("cannot write $known_hosts");
print {$kh} "host1.example.com ssh-ed25519 AAAAC3test\n";
print {$kh} "host2.example.com,host2alias ssh-rsa AAAAB3test\n";
print {$kh} "\@cert-authority *.example.com ssh-ed25519 AAAAC3test\n";
print {$kh} "\@revoked host3.example.com ssh-ed25519 AAAAC3test\n";
print {$kh} "|1|hash-of-something|key\n";
close $kh;

my $test_home = File::Spec->catfile( $tmp, 'home' );
make_path($test_home);

# local $ENV entries last for this file's scope and are inherited by child
# processes. Every state file is redirected into $tmp so the real ~/.ssh and
# cache are never read or written.
local $ENV{HOME}                 = $test_home;
local $ENV{SSH_MENU_KNOWN_HOSTS} = $known_hosts;
local $ENV{SSH_MENU_FREQ_FILE}   = File::Spec->catfile( $tmp, 'frequencies' );
local $ENV{SSH_MENU_ALIAS_FILE}  = File::Spec->catfile( $tmp, 'aliases' );
local $ENV{SSH_MENU_LAST_USER_FILE} = File::Spec->catfile( $tmp, 'last-user' );

# Avoid shell-specific printf/pipelines so these tests also run on Windows.
# Two temporary filehandles stand in for stdin and stdout; open3 dups them into
# the child, and waitpid plus $? give the raw wait status. stdout and stderr
# share one handle, so diagnostics are captured with the menu text.
sub run_perl {
    my ( $input, @args ) = @_;
    my ($in)  = tempfile( DIR => $tmp, UNLINK => 1 );
    my ($out) = tempfile( DIR => $tmp, UNLINK => 1 );
    print {$in} $input;
    seek $in, 0, 0 or die "seek input: $!";
    my $pid = open3(
        '<&' . fileno($in),
        '>&' . fileno($out),
        '>&' . fileno($out),
        $^X, @args
    );
    waitpid $pid, 0;
    my $status = $?;
    seek $out, 0, 0 or die "seek output: $!";
    my $output = do { local $/ = undef; <$out> };
    close $in;
    close $out;
    return ( $output, $status );
}

my ($out) = run_perl( '', $script );

# With EOF on stdin the menu prints and quits. Plain and aliased hosts must
# appear; marker and hashed entries must not be presented as hostnames.
if ( $out !~ /host1\.example\.com/ ) {
    fail_test("plain host not listed in menu output");
}
if ( $out !~ /host2\.example\.com/ ) {
    fail_test("host with alias not listed in menu output");
}
if ( $out =~ /cert-authority/ ) {
    fail_test("\@cert-authority marker line parsed as a host");
}
if ( $out =~ /host3\.example\.com/ ) {
    fail_test("\@revoked marker line parsed as a host");
}

# Deleting a host through the "Manage known_hosts (delete)" menu entry must
# work and must not disturb comments, marker lines or hashed entries.
# Input: manage (3), entry 1, confirm (y), quit (q). host1 is the first
# listable host in the fixture, so entry 1 identifies it deterministically.
my ($del_out)  = run_perl( "3\n1\ny\nq\n", $script );
my ($kh_after) = do {
    open my $fh, '<', $known_hosts or fail_test("cannot read $known_hosts");
    local $/ = undef;
    <$fh>;
};
if ( $del_out !~ /Removed 1 line/ ) {
    fail_test("known_hosts deletion did not report removing one line");
}
if ( $kh_after =~ /^host1\.example\.com\b/m ) {
    fail_test("deleted host1 still present in known_hosts");
}
if ( $kh_after !~ /^host2\.example\.com\b/m ) {
    fail_test("host2 was removed unexpectedly");
}
if ( $kh_after !~ /\@cert-authority/ || $kh_after !~ /\@revoked/ ) {
    fail_test("marker lines were removed unexpectedly");
}
if ( $kh_after !~ /^\|1\|hash-of-something\|key/m ) {
    fail_test("hashed entry was removed unexpectedly");
}

# Deleting through a symlink must update its target and keep the link. When
# the platform refuses to create a symlink (for example, Windows without the
# privilege), report the skip and continue with the configuration check.
{
    my $link_target = File::Spec->catfile( $tmp, 'known_hosts_target' );
    open my $lt, '>', $link_target
      or fail_test("cannot write $link_target");
    print {$lt} "linkhost.example.com ssh-ed25519 AAAAC3link\n";
    close $lt;

    my $link = File::Spec->catfile( $tmp, 'known_hosts_link' );
    my $made = eval { symlink( $link_target, $link ) };
    if ($made) {
        local $ENV{SSH_MENU_KNOWN_HOSTS} = $link;

        # One listable host: delete is menu item 2.
        my ($link_out) = run_perl( "2\n1\ny\nq\n", $script );
        if ( $link_out !~ /Removed 1 line/ ) {
            fail_test("symlink known_hosts deletion did not remove the host");
        }
        if ( !-l $link ) {
            fail_test("known_hosts symlink was replaced by a regular file");
        }
        my $target_after = do {
            open my $fh, '<', $link_target
              or fail_test("cannot read $link_target");
            local $/ = undef;
            <$fh>;
        };
        if ( $target_after =~ /^linkhost\.example\.com\b/m ) {
            fail_test("deleted host still present in symlink target");
        }
    }
    else {
        print "[INFO] symlink creation not permitted; skipping symlink test\n";
    }
}

# -G prints configuration without connecting. Exercise the real exec path,
# including Windows installations under Program Files, for both port forms:
# an empty port exercises the default (22), and 2222 exercises an explicit
# port. The driver is a separate Perl process: its first argument is
# ssh-menu.pl (require runs it as a library), the second is the port to test.
# The driver builds the normal command, inserts -G -F <null device> after
# argv[0], and lets exec_ssh_command replace itself, so stdout is ssh's
# configuration dump.
my $driver = File::Spec->catfile( $tmp, 'ssh-config.pl' );
open my $driver_fh, '>', $driver or die "write $driver: $!";
print {$driver_fh} <<'DRIVER';
require shift;
my $port = shift;
my @cmd = build_ssh_command(find_in_path('ssh'), 'testuser', 'example.com', $port);
splice @cmd, 1, 0, '-G', '-F', File::Spec->devnull();
exec_ssh_command(@cmd);
DRIVER
close $driver_fh;
for my $port ( '', '2222' ) {
    my ( $config, $status ) = run_perl( '', $driver, $script, $port );
    my $expected_port = $port || '22';
    fail_test("SSH configuration failed for port $expected_port")
      if $status
      || $config !~ /^hostname example\.com\r?$/m
      || $config !~ /^user testuser\r?$/m
      || $config !~ /^port $expected_port\r?$/m;
    for my $pattern ( qr/hostkeyalgorithms/,
        qr/pubkeyaccepted(?:algorithms|keytypes)/ )
    {
        my ($list)     = $config =~ /^$pattern (\S+)/m;
        my @algorithms = split /,/, $list // '';
        my %enabled    = map { $_ => 1 } @algorithms;
        my @preferred =
          grep { $enabled{$_} } qw(ssh-mldsa44-ed25519 ecdsa-sha2-nistp384);
        fail_test("Unexpected SSH signature preference for $pattern")
          if !@algorithms || index( $list, join ',', @preferred ) != 0;
    }
}

require $script;
my @args = build_ssh_command( 'ssh', 'testuser', '2001:db8::1', '2222' );
fail_test('SSH user/host arguments are not separately bounded')
  if join( '|', @args ) ne 'ssh|-l|testuser|-p|2222|--|2001:db8::1';
my $merged_state = File::Spec->catfile( $tmp, 'merge-state' );
my %first_view;
my %second_view;
fail_test('first preference edit failed')
  unless edit_preferences( $merged_state, \%first_view, 0,
    sub { $_[0]{first} = 'preserved'; return 1; } );
fail_test('second preference edit failed')
  unless edit_preferences( $merged_state, \%second_view, 0,
    sub { $_[0]{second} = 'added'; return 1; } );
fail_test('preference edit replaced an unrelated entry from disk')
  unless ( $second_view{first} // '' ) eq 'preserved'
  && ( $second_view{second} // '' ) eq 'added';

# Simulate only Windows rename failures in a child interpreter. This exercises
# recovery on every platform; it is not a substitute for native Windows tests.
my $recovery_driver = File::Spec->catfile( $tmp, 'state-recovery.pl' );
open my $recovery_fh, '>', $recovery_driver
  or die "write $recovery_driver: $!";
print {$recovery_fh} <<'RECOVERY';
use strict;
use warnings;
our ( $rename_calls, $fail_restore );
BEGIN {
    *CORE::GLOBAL::rename = sub {
        my ( $from, $to ) = @_;
        $rename_calls++;
        if ( $rename_calls == 1 || $rename_calls == 3
            || ( $rename_calls == 4 && $fail_restore ) )
        {
            $! = 13;
            return 0;
        }
        return CORE::rename( $from, $to );
    };
}
require shift;
{
    no warnings qw(redefine once);
    *is_windows = sub { return 1; };
}
my ( $path, $pending, $fail ) = @ARGV;
$fail_restore = $fail;
exit( replace_state_file( $path, $pending ) ? 1 : 0 );
RECOVERY
close $recovery_fh or die "close $recovery_driver: $!";
for my $fail_restore ( 0, 1 ) {
    my $recovery_dir = File::Spec->catdir( $tmp, "recovery-$fail_restore" );
    make_path($recovery_dir);
    my $path    = File::Spec->catfile( $recovery_dir, 'state' );
    my $pending = File::Spec->catfile( $recovery_dir, 'pending' );
    for my $fixture ( $path, "$path.bak", $pending ) {
        open my $fh, '>', $fixture or die "write $fixture: $!";
        print {$fh} $fixture eq $pending ? 'new' : 'original';
        close $fh or die "close $fixture: $!";
    }
    my ( $output, $status ) =
      run_perl( '', $recovery_driver, $script, $path, $pending, $fail_restore );
    fail_test('state replacement did not report installation failure')
      if $status;
    fail_test('preexisting .bak file was removed') unless -f "$path.bak";
    if ($fail_restore) {
        fail_test('failed restoration did not identify recovery copy')
          unless $output =~ /recovery copy:/;
        my @copies =
          glob File::Spec->catfile( $recovery_dir, 'ssh-menu-backup.*' );
        fail_test('original recovery copy lost') unless @copies == 1;
    }
    else {
        open my $fh, '<', $path or die "read restored $path: $!";
        local $/ = undef;
        my $restored = <$fh>;
        close $fh;
        fail_test('original state was not restored')
          unless $restored eq 'original';
    }
}

# Report one line; failures go to stderr and set a nonzero exit status.
if ($fail) {
    print STDERR "[INFO] test-ssh-menu.pl: FAILED\n";
    exit 1;
}
print "[INFO] test-ssh-menu.pl: passed\n";
exit 0;
