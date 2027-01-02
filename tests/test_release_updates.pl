#!/usr/bin/env perl

# Offline release-update regressions; no administrative entry point is run.
#
# See the LICENSE file at the top of the project tree for copyright and
# license details.

use strict;
use warnings;

use Archive::Tar;
use Digest::SHA        qw(sha256_hex);
use File::Path         qw(make_path);
use FindBin            qw($Bin);
use IO::Compress::Gzip ();
use IO::Compress::Zip  ();
use JSON::PP;
use lib $Bin;
use Test::More;

use TestHarness qw(
  env_with
  find_command
  functions_without_main
  is_linux
  matching_entries
  new_tempdir
  repo_root
  run_command
  slurp
  trim
  write_file
);

plan skip_all => 'Linux release updaters require GNU/Linux' unless is_linux();

my $ROOT = repo_root();

# Source definitions without running the administrative entry point. Set the
# helper paths after loading because some scripts reset PATH and defaults.
sub run_shell {
    my ( $root, $path, $body, %extra ) = @_;
    my $environment = env_with(
        TEST_ROOT      => $root,
        FIXTURE_PERL   => find_command('perl') // 'perl',
        FIXTURE_HELPER => "$ROOT/scripts/release-verify.pl",
        BUILD_HELPER   => "$ROOT/debian/isolated-build.bash",
        RECOVERY       => "$ROOT/debian/simplex-recovery.bash",
        %extra,
    );
    return run_command(
        cmd => [
            'bash',
            '-c',
            functions_without_main("$ROOT/$path") . "\n"
              . 'PERL_CMD=$FIXTURE_PERL RELEASE_HELPER=$FIXTURE_HELPER'
              . "\n"
              . $body
        ],
        env     => $environment,
        timeout => 20,
    );
}

sub archive {
    my ( $root, $entries, $use_prefix ) = @_;
    my $path = "$root/fixture.tar.gz";
    unlink $path if -e $path;
    local $Archive::Tar::DO_NOT_USE_PREFIX = !$use_prefix;
    my $tar = Archive::Tar->new();
    for my $entry (@$entries) {
        my ( $name, $data, $kind ) = @$entry;
        my $type =
            $kind eq 'symlink'  ? Archive::Tar::SYMLINK
          : $kind eq 'hardlink' ? Archive::Tar::HARDLINK
          :                       Archive::Tar::FILE;
        my $linkname = $kind eq 'symlink' ? '/etc/passwd' : '';
        $tar->add_data(
            $name,
            $kind eq 'regular' ? $data : '',
            {
                mode     => oct("755"),
                type     => $type,
                linkname => $linkname,
            }
        ) or die $tar->error;
    }
    $tar->write( $path, Archive::Tar::COMPRESS_GZIP ) or die $tar->error;
    return $path;
}

subtest 'release helper parses JSON without inline Perl' => sub {
    my $helper  = "$ROOT/scripts/release-verify.pl";
    my $payload = {
        tag_name => 'v1.2.3',
        assets   => [
            {
                name                 => 'edit-1.2.3-amd64-linux-gnu.tar.gz',
                browser_download_url => 'https://example.invalid/release',
                digest               => 'sha256:' . ( 'a' x 64 ),
            }
        ],
    };
    my $json = JSON::PP->new->utf8->encode($payload);
    my $perl = find_command('perl') // 'perl';

    my $tag = run_command(
        cmd   => [ $perl, $helper, 'json-tag' ],
        stdin => $json,
    );
    is( $tag->{returncode},     0, 'json-tag succeeds' ) or diag $tag->{stderr};
    is( trim( $tag->{stdout} ), 'v1.2.3', 'json-tag prints the release tag' );

    my $url = run_command(
        cmd => [
            $perl,            $helper,
            'json-asset-url', 'edit-1.2.3-amd64-linux-gnu.tar.gz'
        ],
        stdin => $json,
    );
    is( $url->{returncode}, 0, 'json-asset-url succeeds' )
      or diag $url->{stderr};
    is(
        trim( $url->{stdout} ),
        'https://example.invalid/release',
        'json-asset-url prints the matching URL'
    );
};

subtest 'SimpleXMQ uses numeric tags from every release page' => sub {
    my $root = new_tempdir('simplexmq-pages-');
    my @cmd =
      ( $^X, "$ROOT/scripts/release-verify.pl", 'json-simplexmq-release' );
    my @pages = ( "$root/page-one", "$root/page-two" );
    write_file(
        $pages[0],
        JSON::PP->new->pretty->encode(
            [
                { tag_name => 'v7.9.0' },
                { tag_name => 'v9.0.0-beta.1' },
                { tag_name => 'v10.0.0', draft => 1 },
            ]
        )
    );
    write_file(
        $pages[1],
        JSON::PP->new->pretty->encode(
            [
                { tag_name => 'v7.10.0', prerelease => 1 },
                { tag_name => 'v11.0.0', name       => 'Experimental release' },
                { tag_name => 'v12.0.0-rc.1' },
            ]
        )
    );
    my $result = run_command( cmd => [ @cmd, '--', @pages ] );
    is( $result->{returncode}, 0, 'all pages are accepted' );
    is( decode_json( $result->{stdout} )->{tag_name},
        'v7.10.0', 'numeric prerelease wins by semantic version' );
    $result = run_command( cmd => [ @cmd, 'v7.9.0', '--', @pages ] );
    is( decode_json( $result->{stdout} )->{tag_name},
        'v7.9.0', 'explicit eligible tag is honored' );
    $result = run_command( cmd => [ @cmd, 'v9.0.0-beta.1', '--', @pages ] );
    isnt( $result->{returncode}, 0,
        'an explicitly requested beta is rejected' );
    write_file( $pages[1], '{"message":"API error"}' );
    $result = run_command( cmd => [ @cmd, '--', @pages ] );
    isnt( $result->{returncode}, 0,
        'an invalid later page prevents selection' );
};

subtest 'release ZIP comparison checks one complete executable' => sub {
    my $root  = new_tempdir('release-compare-');
    my $entry = 'tool-linux-x64/tool';
    my $value = "fixture\0" x 9000;
    my $file  = write_file( "$root/local", $value );
    my $path  = "$root/archive.zip";
    my @cmd   = (
        $^X, "$ROOT/scripts/release-verify.pl",
        'zip-compare-entry', $path, $file, $entry
    );
    my $zip = IO::Compress::Zip->new( $path, Name => $entry )
      or die "cannot open ZIP fixture";
    $zip->print($value)                 or die "cannot write ZIP fixture";
    $zip->newStream( Name => 'README' ) or die "cannot add second entry";
    $zip->print('note')                 or die "cannot write second entry";
    $zip->close                         or die "cannot close ZIP fixture";
    my $limit = length($value) + 4;
    is( run_command( cmd => [ @cmd, $limit ] )->{returncode},
        0, 'matching bytes across read boundaries' );
    isnt( run_command( cmd => [ @cmd, $limit - 1 ] )->{returncode},
        0, 'the expansion limit includes other members' );
    my @absent = @cmd;
    $absent[-1] = 'tool-linux-arm64/tool';
    isnt( run_command( cmd => [ @absent, $limit ] )->{returncode},
        0, 'missing file rejected' );

    for my $bad ( 'other', $value . 'x', 'x' . substr( $value, 1 ) ) {
        write_file( $file, $bad );
        isnt( run_command( cmd => [ @cmd, $limit + 1 ] )->{returncode},
            0, 'different file rejected' );
    }
    write_file( $file, $value );
    $zip = IO::Compress::Zip->new( $path, Name => $entry )
      or die "cannot open second ZIP fixture";
    $zip->print($value)               or die "cannot write first copy";
    $zip->newStream( Name => $entry ) or die "cannot add duplicate";
    $zip->print($value)               or die "cannot write duplicate";
    $zip->close or die "cannot close duplicate ZIP fixture";
    isnt( run_command( cmd => [ @cmd, $limit * 2 ] )->{returncode},
        0, 'duplicate member rejected' );
};

subtest 'release helper handles USTAR paths and enforces byte limits' => sub {
    my $root = new_tempdir('release-ustar-');
    my $name = 'release/' . ( 'x' x 98 ) . '/tool';
    my $tar  = archive( $root, [ [ $name, 'data', 'regular' ] ], 1 );
    my $file = "$root/tool";
    my @cmd  = (
        $^X, "$ROOT/scripts/release-verify.pl",
        'tar-extract-entry', $tar, $file, $name
    );
    my $result = run_command( cmd => [ @cmd, 3 ], timeout => 20 );
    isnt( $result->{returncode}, 0, 'oversize entry is rejected' );
    ok( !-e $file, 'entry is not published after limit failure' );
    $result = run_command( cmd => [ @cmd, 4 ], timeout => 20 );
    is( $result->{returncode}, 0, 'full USTAR path is recognized' )
      or diag $result->{stderr};
    is( slurp($file), 'data', 'selected entry is extracted' );
    $result = run_command( cmd => [ @cmd, 4 ], timeout => 20 );
    isnt( $result->{returncode}, 0, 'extractor refuses an existing output' );
    is( slurp($file), 'data', 'existing output remains intact' );
};

subtest 'release extraction requires a private destination' => sub {
    my $root = new_tempdir('release-private-');
    my $archive =
      archive( $root, [ [ 'release/file', 'data', 'regular' ] ], 1 );
    my $destination = "$root/extract";
    mkdir $destination, oct('755') or die "cannot create destination: $!";
    chmod oct('755'), $destination or die "cannot set destination mode: $!";
    my @cmd = (
        $^X, "$ROOT/scripts/release-verify.pl",
        'tar-extract-all', $archive, $destination, 'release', 1024
    );
    my $result = run_command( cmd => \@cmd );
    isnt( $result->{returncode}, 0, 'public extraction root is rejected' );
    chmod oct('700'), $destination or die "cannot make destination private: $!";
    my $external = "$root/external";
    mkdir $external, oct('700') or die "cannot create fixture directory: $!";
    symlink $external, "$destination/release"
      or die "cannot create extractor fixture symlink: $!";
    $result = run_command( cmd => \@cmd );
    isnt( $result->{returncode}, 0,
        'pre-existing linked member parent rejected' );
    ok( !-e "$external/file", 'extractor never writes through linked parent' );
};

subtest 'release extraction checks gzip integrity beyond tar end' => sub {
    for my $kind (qw(corrupt oversized-trailer)) {
        my $root    = new_tempdir('release-stream-');
        my $archive = archive( $root, [ [ 'tool', 'data', 'regular' ] ], 1 );
        if ( $kind eq 'corrupt' ) {
            open my $file, '+<:raw', $archive or die "cannot open fixture: $!";
            seek $file, -8, 2 or die "cannot seek to gzip CRC: $!";
            read( $file, my $crc, 1 ) == 1 or die "cannot read gzip CRC: $!";
            seek $file, -8, 2 or die "cannot return to gzip CRC: $!";
            print {$file} chr( ord($crc) ^ 1 )
              or die "cannot alter fixture: $!";
            close $file or die "cannot close fixture: $!";
        }
        else {
            open my $file, '>>:raw', $archive
              or die "cannot append fixture: $!";
            my $gzip = IO::Compress::Gzip->new($file)
              or die "cannot create trailing gzip member";
            my $chunk = 'x' x ( 1024 * 1024 );

            # The extra stream begins after the first tar end marker.
            for ( 1 .. 196 ) {
                $gzip->print($chunk) or die "cannot write trailing gzip member";
            }
            $gzip->close or die "cannot close trailing gzip member";
            close $file  or die "cannot close appended fixture: $!";
        }
        my $target = "$root/tool";
        my $result = run_command(
            cmd => [
                $^X, "$ROOT/scripts/release-verify.pl",
                'tar-extract-entry', $archive, $target, 'tool', 4
            ],
            timeout => 30,
        );
        isnt( $result->{returncode}, 0,
            "$kind gzip stream fails verification" );
        ok( !-e $target, "$kind stream publishes no output" );
    }
};

subtest 'Fastfetch verifies digest and package metadata before APT' => sub {
    my $root    = new_tempdir('fastfetch-release-');
    my $asset   = 'fastfetch-linux-amd64.deb';
    my $payload = 'fixture package';
    write_file( "$root/package", $payload );
    my $metadata = {
        tag_name => 'v1.2.3',
        assets   => [
            {
                name                 => $asset,
                digest               => 'sha256:' . sha256_hex($payload),
                browser_download_url =>
"https://github.com/fastfetch-cli/fastfetch/releases/download/v1.2.3/$asset",
            }
        ],
    };
    write_file( "$root/metadata", JSON::PP::encode_json($metadata) );
    my $commands = <<'SH';
RELEASE_HELPER="$HELPER_PATH"
perl() { "$PERL_CMD" "$@"; }
get_release_metadata() { cat "$TEST_ROOT/metadata"; }
detect_pkg_arch() { printf '%s\n' amd64; }
fastfetch() { printf '%s\n' 'fastfetch 0.0.1'; }
net_curl() { cp -- "$TEST_ROOT/package" "$3"; }
dpkg() { printf '%s\n' amd64; }
dpkg-deb() {
    case "$3" in
    Version) printf '%s\n' 1.2.3 ;;
    Package) printf '%s\n' "$PACKAGE_NAME" ;;
    Architecture) printf '%s\n' amd64 ;;
    esac
}
apt-get() { printf '%s\n' called >"$TEST_ROOT/apt.log"; }
run_fastfetch_update
SH
    my %context = ( HELPER_PATH => "$ROOT/scripts/release-verify.pl" );
    my $script  = 'debian/update-fastfetch.bash';
    my $result =
      run_shell( $root, $script, $commands, %context, PACKAGE_NAME => 'other' );
    isnt( $result->{returncode}, 0, 'unexpected package is rejected' );
    like(
        $result->{stderr},
        qr/package metadata does not match/,
        'verified bytes reach package metadata validation'
    );
    ok( !-e "$root/apt.log", 'APT not called for wrong package metadata' );
    $result = run_shell( $root, $script, $commands, %context,
        PACKAGE_NAME => 'fastfetch' );
    is( $result->{returncode}, 0, 'verified package is installed' )
      or do { diag $result->{stdout} . $result->{stderr}; return; };
    is( slurp("$root/apt.log"), "called\n", 'verified package reaches APT' );
};

subtest 'msedit checks digest and exact entry' => sub {
    for my $kind (qw(valid digest duplicate link)) {
        subtest $kind => sub {
            my $root = new_tempdir('release-msedit-');
            my $work = "$root/work";
            mkdir $work, oct('700') or die "cannot create private work dir: $!";
            my $binary = "$root/bin/edit";
            write_file( $binary, 'previous' );

            my @entries = ( [ 'edit', 'new', 'regular' ] );
            @entries = ( @entries, @entries )        if $kind eq 'duplicate';
            @entries = ( [ 'edit', '', 'symlink' ] ) if $kind eq 'link';
            my $fixture = archive( $root, \@entries );
            my $digest  = sha256_hex( slurp($fixture) );
            $digest = '0' x 64 if $kind eq 'digest';

            my $result = run_shell(
                $root,
                'debian/update-msedit.bash',
                <<'SH',
WORK_DIR="$TEST_ROOT/work"
INSTALL_DIR="$TEST_ROOT/bin"
net_curl() { cp -- "$FIXTURE" "${@: -1}"; }
run_root() { "$@"; }
install_msedit https://github.com/microsoft/edit/releases/download/v2.0.0/fixture "$DIGEST"
SH
                FIXTURE => $fixture,
                DIGEST  => 'sha256:' . $digest,
            );

            my $valid = $kind eq 'valid';
            is(
                $result->{returncode} == 0 ? 1 : 0,
                $valid                     ? 1 : 0,
                "$kind archive outcome"
            ) or diag $result->{stderr};
            is(
                slurp($binary),
                $valid ? 'new' : 'previous',
                "$kind keeps the expected binary"
            );
        };
    }
};

subtest 'source builds require separate identities and private output' => sub {
    for my $program (qw(btop lyrebird)) {
        my $root   = new_tempdir("release-$program-build-");
        my $script = "debian/update-$program.bash";
        my $source = slurp("$ROOT/$script");
        like(
            $source,
            qr/check_build_backend \Q$program\E\b/,
            "$program checks its dedicated account"
        );
        like(
            $source,
            qr/regular_build_output /,
            "$program checks build artifacts"
        );
        my $result = run_shell(
            $root,
            $script,
            <<'SH',
source "$BUILD_HELPER"
BUILD_TASK=$TEST_ROOT
systemd-run() {
    printf '%s\n' "$@"
    cat >/dev/null
    return "$UNIT_STATUS"
}
UNIT_STATUS=0
run_transient_build sample "$SOURCE_HELPER" "one argument"
if run_transient_build sample "$TEST_ROOT/missing" unused >/dev/null; then
    exit 96
fi
UNIT_STATUS=9
if run_transient_build sample '' quiet >/dev/null; then exit 90; fi
getent() { return "$LOOKUP_STATUS"; }
LOOKUP_STATUS=2
unused_build_identity sample
for LOOKUP_STATUS in 0 1; do
    if unused_build_identity sample; then exit 91; fi
done
getent() {
    case $1 in
    passwd) printf '%s:x:%s:4000::/nonexistent:%s\n' "$ACCOUNT" "$USER_ID" "$LOGIN" ;;
    group) printf '%s:x:4000:\n' "$GROUP" ;;
    esac
}
ACCOUNT=$PROGRAM-build
GROUP=$ACCOUNT
LOGIN=/usr/sbin/nologin
USER_ID=4001
check_build_account "$ACCOUNT"
for USER_ID in 0 65534; do
    if check_build_account "$ACCOUNT"; then exit 92; fi
done
USER_ID=4001
GROUP=other
if check_build_account "$ACCOUNT"; then exit 93; fi
GROUP=$ACCOUNT
LOGIN=/bin/bash
if check_build_account "$ACCOUNT"; then exit 94; fi
SH
            PROGRAM       => $program,
            SOURCE_HELPER => "$ROOT/debian/../scripts/release-verify.pl",
        );
        is( $result->{returncode}, 0, 'identity checks with simulated NSS' )
          or diag $result->{stderr};
        for my $required (
            '--wait',
            '--collect',
            '--pipe',
            'DynamicUser=yes',
            'KillMode=control-group',
            'CacheDirectory=sample',
            'CacheDirectoryMode=0700',
            'ProtectSystem=strict',
            'NoNewPrivileges=yes',
            'one argument',
            "LoadCredential=worker:$root/worker",
            "LoadCredential=release-verify:$ROOT/scripts/release-verify.pl",
          )
        {
            like( $result->{stdout}, qr/^\Q$required\E$/m,
                "unit receives $required" );
        }
    }

    my $root   = new_tempdir('release-publish-');
    my $output = write_file( "$root/work/bin/tool", "fixture\n" );
    write_file( "$root/other", "unrelated\n" );
    symlink 'bin',      "$root/work/alias" or die "symlink fixture: $!";
    symlink 'bin/tool', "$root/work/link"  or die "symlink fixture: $!";
    link "$root/other", "$root/work/hardlink" or die "link fixture: $!";
    my $result = run_shell(
        $root,
        'debian/update-btop.bash',
        <<'SH',
source "$BUILD_HELPER"
BUILD_DIR=$TEST_ROOT/work
regular_build_output "$BUILD_DIR/bin/tool"
for file in alias/tool link hardlink bin ../other absent; do
    if regular_build_output "$BUILD_DIR/$file"; then exit 95; fi
done
SH
    );
    is( $result->{returncode}, 0,
        'publisher requires an ordinary file without aliases' );
    is( slurp($output), "fixture\n", 'output checks leave the file intact' );
};

subtest 'btop checks the isolated probe exit status' => sub {
    my $root  = new_tempdir('release-btop-probe-');
    my $probe = <<'SH';
type() { printf '%s\n' /fixture/btop; }
run_isolated_build() {
    printf 'btop version: v1.2.3\nother version: v9.9.9\n'
    return "$PROBE_STATUS"
}
if is_up_to_date v1.2.3; then exit 0; fi
exit 90
SH
    my $run = sub {
        return run_shell( $root, 'debian/update-btop.bash', $probe,
            PROBE_STATUS => $_[0] );
    };
    is( $run->(0)->{returncode}, 0, 'use the first version on success' );
    my $failed = $run->(7);
    is( $failed->{returncode}, 1, 'a failed probe stops the updater' );
    like(
        $failed->{stderr},
        qr/Cannot check the installed btop version/,
        'do not convert a probe failure into an installation request'
    );
};

subtest 'btop fallback requires exact safe source tree' => sub {
    for my $kind (qw(valid traversal duplicate link hardlink wrong-root)) {
        subtest $kind => sub {
            my $root    = new_tempdir('release-btop-');
            my @entries = ( [ 'btop-1.0.0/Makefile', "all:\n", 'regular' ] );
            push @entries, [ 'btop-1.0.0/../../outside', 'bad', 'regular' ]
              if $kind eq 'traversal';
            @entries = ( @entries, @entries ) if $kind eq 'duplicate';
            push @entries, [ 'btop-1.0.0/link', '', 'symlink' ]
              if $kind eq 'link';
            push @entries, [ 'btop-1.0.0/link', '', 'hardlink' ]
              if $kind eq 'hardlink';
            @entries = ( [ 'other/Makefile', 'wrong', 'regular' ] )
              if $kind eq 'wrong-root';

            my $fixture     = archive( $root, \@entries );
            my $destination = "$root/source-$kind";
            my $stale       = "$destination/btop-stale";
            write_file( "$stale/Makefile", 'stale' );

            my $result = run_shell(
                $root,
                'debian/update-btop.bash',
                <<'SH',
git() { return 1; }
curl() { cp -- "$FIXTURE" "${@: -1}"; }
BUILD_STAGE=$TEST_ROOT
cp -- "$RELEASE_HELPER" "$BUILD_STAGE/release-verify"
fetch_source v1.0.0 "$DESTINATION"
SH
                FIXTURE     => $fixture,
                DESTINATION => $destination,
            );

            my $valid = $kind eq 'valid';
            is(
                $result->{returncode} == 0 ? 1 : 0,
                $valid                     ? 1 : 0,
                "$kind archive outcome"
            ) or diag $result->{stderr};
            if ($valid) {
                my $source = trim( $result->{stdout} );
                isnt( $source, $stale, 'fresh source tree is selected' );
                is( slurp("$source/Makefile"),
                    "all:\n", 'source content is intact' );
            }
            else {
                is_deeply(
                    [ matching_entries( $destination, qr/^btop-source\./ ) ],
                    [], "$kind leaves no source temporary" );
            }
            ok( !-e "$root/outside",
                'nothing is written outside the destination' );
        };
    }
};

subtest 'btop preparation failure is checked in conditional context' => sub {
    my $root = new_tempdir('release-btop-failure-');
    my $fixture =
      archive( $root, [ [ 'btop-1.0.0/Makefile', 'safe', 'regular' ] ] );

    for my $failure (qw(download mktemp)) {
        subtest $failure => sub {
            my $destination = "$root/$failure";
            make_path($destination);
            write_file( "$destination/btop.tar.gz", slurp($fixture) );

            my $result = run_shell(
                $root,
                'debian/update-btop.bash',
                <<'SH',
cd "$TEST_ROOT"
git() { return 1; }
curl() {
    [[ $FAILURE != download ]] || return 1
    cp -- "$FIXTURE" "${@: -1}"
}
mktemp() { return 1; }
BUILD_STAGE=$TEST_ROOT
if fetch_source v1.0.0 "$DESTINATION"; then exit 99; fi
SH
                FIXTURE     => $fixture,
                DESTINATION => $destination,
                FAILURE     => $failure,
            );

            is( $result->{returncode}, 0,
                "$failure is handled in a conditional" )
              or diag $result->{stderr};
            ok( !-e "$root/btop-1.0.0",
                "$failure does not leave a source tree" );
        };
    }
};

subtest 'rustup native installer checks digest before execution' => sub {
    my $root      = new_tempdir('release-rustup-');
    my $installer = "$root/rustup-fixture";
    write_file( $installer, <<'SH' );
#!/bin/sh
mkdir -p "$HOME/.cargo/bin"
printf '#!/bin/sh\nexit 0\n' >"$HOME/.cargo/bin/cargo"
chmod 700 "$HOME/.cargo/bin/cargo"
: >"$HOME/rustup-executed"
SH
    my $digest = sha256_hex( slurp($installer) );

    for my $valid ( 0, 1 ) {
        my $label = $valid ? 'valid' : 'invalid';
        subtest $label => sub {
            my $home = "$root/home-$valid";
            make_path( $home, "$home/tmp" );

            my $result = run_shell(
                $root,
                'secureblue/update-arti-oniux.bash',
                <<'SH',
HOME=$FAKE_HOME
export HOME TMPDIR="$HOME/tmp"
ensure_brew_path() { return 0; }
command() {
    if [[ ${1:-} == -v ]]; then
        case "${2:-}" in
        cargo) [[ -f $HOME/rustup-executed ]] || return 1 ;;
        rustc|brew|brew-proxy) return 1 ;;
        esac
    fi
    builtin command "$@"
}
uname() { printf 'x86_64\n'; }
curl() {
    printf '%s\n' "$*" >>"$HOME/downloads"
    if [[ $* == *rustup-init.sha256* ]]; then
        printf '%s  rustup-init\n' "$DIGEST" >"${@: -1}"
    else cp -- "$FIXTURE" "${@: -1}"; fi
}
RUSTUP_VERSION=1.29.3
ensure_rust
SH
                FIXTURE   => $installer,
                DIGEST    => $valid ? $digest : ( '0' x 64 ),
                FAKE_HOME => $home,
            );

            is(
                $result->{returncode} == 0 ? 1 : 0,
                $valid                     ? 1 : 0,
                'digest outcome'
            ) or diag $result->{stderr};
            is(
                -e "$home/rustup-executed" ? 1 : 0,
                $valid                     ? 1 : 0,
                'installer only runs with a valid digest'
            );
            like(
                slurp("$home/downloads"),
qr{/rustup/archive/1\.29\.3/x86_64-unknown-linux-gnu/rustup-init},
                'release URL uses the requested version and architecture'
            );
            is_deeply( [ matching_entries( "$home/tmp", qr/./ ) ],
                [], 'temporary directory is cleaned' );
        };
    }
};

subtest 'argon validates both scripts before first execution' => sub {
    my $root   = new_tempdir('release-argon-two-');
    my $script = "$root/first.sh";
    write_file( $script, "#!/bin/sh\n: >\"\$TEST_ROOT/executed\"\n" );
    my $digest = sha256_hex( slurp($script) );

    my $result = run_shell(
        $root,
        'debian/update-argon-one-v3.bash',
        <<'SH',
EEPROM_SHA256=$DIGEST
CONTROL_SHA256=$(printf '%064d' 0)
ARGON_EEPROM_SCRIPT=$FIXTURE
ARGON_CONTROL_SCRIPT=$FIXTURE
ask_reboot() { :; }
run_update
SH
        DIGEST  => $digest,
        FIXTURE => $script,
    );

    isnt( $result->{returncode}, 0, 'control script digest failure is fatal' );
    ok( !-e "$root/executed", 'neither script is executed' );
};

sub go_update {
    my ( $root, $failure, $bad_digest ) = @_;
    my $installation = "$root/install";
    write_file( "$installation/go/previous", 'keep' );
    my $fixture = archive(
        $root,
        [
            [
                'go/bin/go',
                "#!/bin/sh\nprintf 'go version go1.99.1 linux/amd64\\n'\n",
                'regular'
            ]
        ]
    );
    my $digest   = sha256_hex( slurp($fixture) );
    my $metadata = "$root/release.json";
    write_file(
        $metadata,
        JSON::PP->new->utf8->encode(
            [
                {
                    files => [
                        {
                            filename => 'go1.99.1.linux-amd64.tar.gz',
                            sha256   => $bad_digest ? ( '0' x 64 ) : $digest,
                        }
                    ],
                }
            ]
        )
    );

    my $result = run_shell(
        $root,
        'debian/update-golang.bash',
        <<'SH',
INSTALL_DIR="$TEST_ROOT/install"
GO_ROOT="$INSTALL_DIR/go"
get_latest_go_version() { printf 'go1.99.1'; }
detect_go_arch() { printf 'amd64'; }
ensure_go_path_in_etc_profile() { :; }
net_curl() {
    if [[ $* == *mode=json* ]]; then cp -- "$METADATA" "${@: -1}";
    else cp -- "$FIXTURE" "${@: -1}"; fi
}
mv() {
    if [[ $FAILURE == activate && ${3:-} == *'.go-install.'*/go ]]; then return 1; fi
    command mv "$@"
    if [[ $FAILURE == signal && ${3:-} == "$GO_ROOT" ]]; then kill -TERM "$$"; fi
}
run_golang_update
SH
        FIXTURE  => $fixture,
        METADATA => $metadata,
        FAILURE  => $failure // '',
    );
    return ( $result, $installation );
}

subtest 'go success preserves backup and cleans transaction' => sub {
    my $root = new_tempdir('release-go-success-');
    my ( $result, $installation ) = go_update($root);
    is( $result->{returncode}, 0, 'update succeeds' ) or diag $result->{stderr};
    ok( -f "$installation/go/bin/go", 'new Go binary is active' );
    my @backups       = matching_entries( $installation, qr/^\.go-backup\./ );
    my @with_previous = grep { -f "$installation/$_/go/previous" } @backups;
    is( scalar @with_previous, 1, 'one backup contains the previous Go tree' );
    is_deeply( [ matching_entries( $installation, qr/^\.go-install\./ ) ],
        [], 'staging directory is removed' );
    ok( !-e "$installation/.go-update.lock", 'update lock is released' );
};

subtest 'go activation failure restores original' => sub {
    my $root = new_tempdir('release-go-activate-');
    my ( $result, $installation ) = go_update( $root, 'activate' );
    isnt( $result->{returncode}, 0, 'activation failure is fatal' );
    is( slurp("$installation/go/previous"),
        'keep', 'previous tree is restored' );
    ok( !-e "$installation/.go-update.lock", 'update lock is released' );
};

subtest 'go signal during activation restores original' => sub {
    my $root = new_tempdir('release-go-signal-');
    my ( $result, $installation ) = go_update( $root, 'signal' );
    is( $result->{returncode}, 143, 'TERM exits with status 143' )
      or diag $result->{stderr};
    is( slurp("$installation/go/previous"),
        'keep', 'previous tree is restored' );
    ok( !-e "$installation/.go-update.lock", 'update lock is released' );
};

subtest 'go digest failure keeps original' => sub {
    my $root = new_tempdir('release-go-digest-');
    my ( $result, $installation ) = go_update( $root, '', 1 );
    isnt( $result->{returncode}, 0, 'digest failure is fatal' );
    is( slurp("$installation/go/previous"),
        'keep', 'previous tree is preserved' );
};

subtest 'argon local reviewed scripts require matching digest' => sub {
    my $root   = new_tempdir('release-argon-local-');
    my $source = "$root/reviewed.sh";
    write_file( $source, "#!/bin/bash\nexit 0\n" );
    my $digest = sha256_hex( slurp($source) );

    for my $expected ( $digest, '0' x 64 ) {
        my $result = run_shell(
            $root,
            'debian/update-argon-one-v3.bash',
'download_remote_script unused "$TEST_ROOT/pending.sh" "$DIGEST" "$FIXTURE"',
            DIGEST  => $expected,
            FIXTURE => $source,
        );
        my $valid = $expected eq $digest;
        is(
            $result->{returncode} == 0 ? 1         : 0,
            $valid                     ? 1         : 0,
            $valid ? 'matching digest is accepted' : 'wrong digest is rejected'
        ) or diag $result->{stderr};
    }
};

subtest 'SimpleXMQ backend selection stays separate from migration' => sub {
    my $root   = new_tempdir('simplex-store-');
    my $script = 'debian/update-simplex-servers.bash';
    my $result = run_shell( $root, $script, <<'BASH' );
server_asset smp x86-64
POSTGRES=1
server_asset xftp aarch64
write_unit smp smp smp-server
BASH
    is( $result->{returncode}, 0, 'render server choices offline' );
    like(
        $result->{stdout},
        qr/^smp-server-ubuntu-24_04-x86-64$/m,
        'ordinary SMP asset'
    );
    like(
        $result->{stdout},
        qr/^xftp-server-postgres-ubuntu-24_04-aarch64$/m,
        'PostgreSQL XFTP asset'
    );
    like(
        $result->{stdout},
        qr/start --confirm-migrations up /,
        'upward migrations in new unit'
    );
    my $smp = "store_queues = database\nstore_messages = database\n";

    for my $case (
        [ 'smp',  1, $smp,                               0 ],
        [ 'smp',  0, $smp,                               1 ],
        [ 'smp',  1, "store_queues = database\n",        1 ],
        [ 'smp',  1, $smp . "store_messages = memory\n", 1 ],
        [ 'xftp', 1, "store_files = database\n",         0 ],
        [ 'xftp', 0, "store_files = database\n",         1 ],
        [ 'xftp', 1, "# store_files = database\n",       1 ],
        [ 'xftp', 0, "store_files = memory\n",           0 ],
      )
    {
        my ( $server, $pg, $settings, $status ) = @{$case};
        write_file( "$root/server.ini", "[STORE_LOG]\n$settings" );
        $result = run_shell(
            $root, $script,
            'POSTGRES=$PG; check_store_ini "$SERVER" "$TEST_ROOT/server.ini"',
            PG     => $pg,
            SERVER => $server
        );
        is( $result->{returncode}, $status, "$server selection pg=$pg" );
    }
};

subtest 'Cold snapshots keep matching configuration and state names' => sub {
    my $root   = new_tempdir('simplex-cold-');
    my $result = run_shell(
        $root, 'debian/update-simplex-servers.bash', <<'BASH'
source "$RECOVERY"
cd "$TEST_ROOT"
mkdir -p etc/simplex var/simplex recovery
echo settings >etc/simplex/common
echo data >var/simplex/common
snapshot_simplexmq etc/simplex var/simplex recovery
cmp etc/simplex/common recovery/config/common
cmp var/simplex/common recovery/state/common
if snapshot_simplexmq etc/simplex missing recovery 2>/dev/null; then exit 1; fi
BASH
    );
    is( $result->{returncode}, 0, 'separate copies and failure handling' )
      or diag $result->{stderr};
};

subtest 'SimpleXMQ keeps the failed candidate stopped after a restart' => sub {
    my $root   = new_tempdir('simplex-restart-');
    my $result = run_shell(
        $root, 'debian/update-simplex-servers.bash', <<'BASH'
source "$RECOVERY"
cd "$TEST_ROOT"
mkdir -p etc/simplex var/simplex recovery
echo previous >binary
echo candidate >pending
PENDING=pending
df() { echo 999999999; }
mktemp() { echo "$TEST_ROOT/recovery"; }
sleep() { :; }
systemctl() {
    case "$1" in
        is-active) return 0 ;;
        show) if [[ $* == *Result* ]]; then echo success; else echo 1; fi ;;
        *) echo "$1" >>trace ;;
    esac
}
replace_simplexmq binary etc/simplex var/simplex smp.service
BASH
    );
    isnt( $result->{returncode}, 0, 'unexpected restart aborts activation' );
    is( slurp("$root/trace"), "stop\nstart\nstop\n",   'no blind rollback' );
    is( slurp("$root/recovery/binary"), "previous\n",  'backup retained' );
    is( slurp("$root/binary"),          "candidate\n", 'candidate retained' );
};

subtest 'Chat Relay PostgreSQL unit and rehearsal use separate databases' =>
  sub {
    my $root   = new_tempdir('relay-postgres-');
    my $result = run_shell(
        $root, 'debian/update-simplex-servers.bash', <<'BASH'
source "$RECOVERY"
write_unit chat-relay relay simplex-chat-relay
POSTGRES=1
write_unit chat-relay relay simplex-chat-relay
runuser() {
    printf '%s\n' "$*" >>"$TEST_ROOT/trace"
    if [[ $4 == pg_dump ]]; then printf 'fixture dump\n'; fi
    if [[ $4 == psql ]]; then cat >>"$TEST_ROOT/trace"; echo 2; fi
}
chown() { :; }
chmod() { :; }
install() { :; }
systemd-run() { printf '%s\n' "$*" >>"$TEST_ROOT/trace"; }
rehearse_relay_postgres candidate "$TEST_ROOT" "$TEST_ROOT" /fixture/bin
BASH
    );
    is( $result->{returncode}, 0, 'render and rehearse offline' )
      or diag $result->{stderr};
    like(
        $result->{stdout},
        qr{-d /var/opt/simplex-relay/relay },
        'SQLite retains its file prefix'
    );
    like(
        $result->{stdout},
qr{--database=postgresql://relay@/simplex_relay\?host=/var/run/postgresql --schema-prefix=relay --create-schema --yes-migrate},
        'PostgreSQL unit uses the dedicated database and both schemas'
    );
    my $trace = slurp("$root/trace");
    like(
        $trace,
        qr/-u postgres .*CREATE ROLE relay LOGIN NOSUPERUSER/,
        'administrator creates an ordinary client'
    );
    like(
        $trace,
        qr/-u relay -- pg_restore .*--no-owner/,
        'ordinary role restores its own schemas'
    );
    is( scalar( () = $trace =~ /NOT rolsuper/g ),
        2, 'schema ownership checked before and after the migration' );
    like(
        $trace,
qr{pg_dump .*host=/var/run/postgresql --schema=relay_chat_schema --schema=relay_agent_schema},
        'dump reads both production schemas'
    );
    like(
        $trace,
        qr{PrivateNetwork=yes .*candidate .*host=\Q$root\E/socket},
        'candidate rehearses against the temporary socket in isolation'
    );
  };

subtest 'Ianus checks both Cabal plans before publishing' => sub {
    my $root = new_tempdir('ianus-plan-');
    write_file("$root/src/Ianus/LinkRegistry/Postgres.hs");
    my $body = <<'BASH';
cd "$TEST_ROOT"
checks=0
python3() {
    [[ $* == "-B scripts/build-record.py check-backend $DRIVER --plan plan.json" ]]
    checks=$((checks + 1))
    echo verify
    [[ $checks != "$FAIL_AT" ]] || exit 17
}
mock_cabal() {
    [[ $1 == build && $2 == --ghc-options=-Werror ]]
    [[ $* == *"ianus:exe:ianus ianus:test:ianus-unit ianus:test:ianus-integration" ]]
    if [[ $* == *--dry-run* ]]; then echo plan; else echo build; fi
}
build_targets mock_cabal "$DRIVER" plan.json --ghc-options=-Werror
echo ready
BASH
    for my $driver (qw(sqlite postgresql)) {
        for my $fail ( 0, 1, 2 ) {
            my $r = run_shell(
                $root, 'debian/update-ianus.bash', $body,
                DRIVER  => $driver,
                FAIL_AT => $fail,
            );
            my $trace = "plan\nverify\n";
            $trace .= "build\nverify\n" unless $fail == 1;
            $trace .= "ready\n"         unless $fail;
            is( $r->{returncode}, $fail ? 17 : 0, "$driver failure $fail" )
              or diag $r->{stderr};
            is( $r->{stdout}, $trace, "$driver plan check order" );
        }
    }
};

subtest 'Ianus PostgreSQL deployment assets and storage preflight' => sub {
    my $root   = new_tempdir('ianus-store-');
    my $script = 'debian/update-ianus.bash';
    my $site   = "$root/config/ianus.toml";
    my $unit   = "$root/contrib/systemd/ianus.service";
    write_file( $site,
"[storage]\ndirectory = \"$root\"\nencrypted = true\nencrypt_links = false\n"
    );
    write_file( $unit, "[Service]\nLoadCredential=db-key:/etc/ianus/db-key\n" );
    my $result = run_shell( $root, $script, <<'BASH' );
check_storage "$TEST_ROOT/config/ianus.toml" "$TEST_ROOT" sqlite
prepare_postgres_assets "$TEST_ROOT"
check_storage "$TEST_ROOT/config/ianus.toml" "$TEST_ROOT" postgresql
BASH
    is( $result->{returncode}, 0, 'validated generated template' )
      or diag $result->{stderr};
    like(
        slurp($unit),
        qr{^LoadCredential=postgres-dsn:/etc/ianus/postgres-dsn$}m,
        'DSN credential mapping'
    );
    my $check = 'check_storage "$TEST_ROOT/config/ianus.toml" "$TEST_ROOT"';
    $result = run_shell( $root, $script, "$check sqlite" );
    isnt( $result->{returncode}, 0, 'refuses default build over PostgreSQL' );
    write_file("$root/links.sqlite3.established");
    $result = run_shell( $root, $script, "$check postgresql" );
    isnt( $result->{returncode}, 0, 'refuses legacy link archive marker' );
};

subtest 'Ianus preserves the optional identity guard' => sub {
    my $root   = new_tempdir('ianus-identity-');
    my $script = 'debian/update-ianus.bash';
    my $site   = "$root/ianus.toml";
    my $check  = 'check_storage "$TEST_ROOT/ianus.toml" "$TEST_ROOT"';
    my $key    = 'require_existing_identity';
    for my $backend (qw(sqlite postgresql)) {
        my $base = "[storage]\ndirectory = \"$root\"\n";
        $base .=
          $backend eq 'sqlite'
          ? "encrypted = true\n"
          : "backend = \"postgresql\"\nencrypted = false\n";
        for my $value (qw(true false)) {
            my $config = $base . "$key = $value # site policy\n";
            write_file( $site, $config );
            my $result = run_shell( $root, $script, "$check $backend" );
            is( $result->{returncode}, 0, "$backend accepts $value" )
              or diag $result->{stderr};
            is( slurp($site), $config, 'site policy unchanged' );
        }
        for my $bad ( '"true"', '1', "true\n$key = false", "true\nother = 1" ) {
            write_file( $site, $base . "$key = $bad\n" );
            my $result = run_shell( $root, $script, "$check $backend" );
            isnt( $result->{returncode}, 0, "$backend rejects $bad" );
        }
    }
};

subtest 'Ianus must stay active without an automatic restart' => sub {
    my $root = new_tempdir('ianus-health-');
    for my $mode (qw(stable restart crash)) {
        my $result = run_shell( $root, 'debian/update-ianus.bash',
            <<'BASH', MODE => $mode );
sleep() { :; }
systemctl() {
    if [[ $1 == is-active ]]; then
        [[ $MODE != crash || $attempt -lt 3 ]]
    elif [[ $MODE == restart ]]; then echo 1; else echo 0; fi
}
verify_ianus_activation
BASH
        is( $result->{returncode}, $mode eq 'stable' ? 0 : 1, "Ianus $mode" );
    }
};

subtest 'build evidence binds candidate to solver and index' => sub {
    my $root = new_tempdir('build-evidence-');
    my $r    = run_shell( $root, 'debian/update-ianus.bash',
        <<'BASH', HELPER => "$ROOT/debian/ghcup-build.bash" );
source "$HELPER"
cd "$TEST_ROOT"
STATE_DIRECTORY=$PWD CABAL_DIR=$PWD ghc=/bin/echo cabal=/bin/echo
mkdir -p packages/hackage.haskell.org
echo fixture >packages/hackage.haskell.org/01-index.timestamp
echo project >cabal.project
echo plan >plan
echo binary >candidate
record_haskell_build test revision sqlite cabal.project plan candidate
cd test.build.*
grep -qx index_timestamp=fixture manifest
grep -qx revision=revision manifest
grep -E '^[0-9a-f]{64}  ' manifest | sha256sum --check
BASH
    is( $r->{returncode}, 0, 'manifest captures build evidence' )
      or diag $r->{stderr};
};

done_testing();
