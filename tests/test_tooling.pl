#!/usr/bin/env perl

# Offline checks for validator immutability and installer error propagation.
#
# See the LICENSE file at the top of the project tree for copyright and
# license details.

use strict;
use warnings;

use Cwd        qw(abs_path);
use File::Path qw(make_path);
use File::Temp ();
use FindBin    qw($Bin);
use lib $Bin;
use Test::More;

use TestHarness qw(
  collect_output
  dir_entries
  env_with
  files_under
  find_command
  find_files
  is_linux
  new_tempdir
  read_line
  repo_root
  run_command
  run_concurrent
  slurp
  spawn_command
  trim
  write_file
);

my $REPO = repo_root();

subtest 'child deadline continues beyond output EOF' => sub {
    plan skip_all => 'POSIX pipe and signal semantics required'
      if $^O eq 'MSWin32';
    my $command =
      { cmd => [ '/bin/sh', '-c', 'exec 1>&- 2>&-; exec sleep 2', ], };
    my $result = run_command( %$command, timeout => 0.5 );
    ok( $result->{timed_out}, 'single process timed out after EOF' );
    isnt( $result->{returncode}, 0, 'single process was terminated' );
    my $results = run_concurrent( [$command], 0.5 );
    ok( $results->[0]{timed_out}, 'concurrent process timed out after EOF' );
    isnt( $results->[0]{returncode}, 0, 'concurrent process was terminated' );
};

# Use a closed PATH so a tool deleted by a strict-mode test cannot be found
# elsewhere on the host. Keep real utilities only for shell and file operations.
sub build_fixture {
    my ($base) = @_;
    $base //= new_tempdir('tooling-tests-');
    my $bin  = "$base/bin";
    my $logs = "$base/logs";
    make_path( $bin, $logs );

    for my $name (
        qw(
        uname find sed grep mktemp rm sort wc tr awk dirname mkdir sh bash
        cat printf perl cksum cmp mv rmdir readlink
        )
      )
    {
        my $command = find_command($name);
        next unless defined $command;
        symlink( $command, "$bin/$name" )
          or die "cannot link $name: $!";
    }

    unlink "$bin/uname" if -e "$bin/uname" || -l "$bin/uname";
    write_file( "$bin/uname", "#!/bin/sh\nprintf '%s\\n' Linux\n" );
    chmod 0755, "$bin/uname" or die "cannot chmod uname mock: $!";

    my $perl = find_command('perl') // $^X;
    my $mock = slurp("$REPO/tests/fixtures/mock-command.pl");
    $mock =~ s/__PERL__/$perl/;
    for my $name (qw(shfmt perltidy mbake ruff perlcritic checkmake bmake)) {
        write_file( "$bin/$name", $mock );
        chmod 0755, "$bin/$name" or die "cannot chmod $name mock: $!";
    }

    my $checkbashisms = slurp("$REPO/tests/fixtures/mock-checkbashisms.pl");
    $checkbashisms =~ s/__PERL__/$perl/;
    write_file( "$bin/checkbashisms", $checkbashisms );
    chmod 0755, "$bin/checkbashisms"
      or die "cannot chmod checkbashisms mock: $!";

    my $shell = find_command('sh');
    die 'sh is required' unless defined $shell;
    symlink( $shell, "$bin/ksh" ) or die "cannot link ksh: $!";

    my $environment = env_with(
        PATH           => $bin,
        TMPDIR         => $logs,
        PERL_LOCAL_LIB => "$base/missing",
    );
    return {
        base => $base,
        bin  => $bin,
        logs => $logs,
        env  => $environment,
    };
}

sub run_validator {
    my ( $fixture, $kind, $root, @flags ) = @_;
    return run_command(
        cmd =>
          [ '/bin/sh', "$REPO/tests-format/validate-$kind.sh", @flags, $root ],
        env     => $fixture->{env},
        timeout => 30,
    );
}

subtest 'check never rewrites and format is explicit' => sub {
    my $sandbox = File::Temp->newdir( 'tooling-tests-XXXXXX', TMPDIR => 1 );
    my $fixture = build_fixture("$sandbox");
    for my $case (
        [
            'shell', 'sample.sh',
            "#!/bin/sh\n# UNFORMATTED\nprintf '%s\\n' ok\n"
        ],
        [ 'perl',   'sample.pl', "# UNFORMATTED\nuse strict; use warnings;\n" ],
        [ 'make',   'Makefile',  "# UNFORMATTED\nall:\n\t\@true\n" ],
        [ 'python', 'sample.py', "# UNFORMATTED\nprint('ok')\n" ],
      )
    {
        my ( $kind, $name, $content ) = @$case;
        subtest $kind => sub {
            my $root = "$fixture->{base}/$kind";
            make_path($root);
            my $source = "$root/$name";
            write_file( $source,                      $content );
            write_file( "$root/.cache/sentinel",      'keep' );
            write_file( "$root/.ruff_cache/sentinel", 'keep' );

            my $before = files_under($root);
            my $check  = run_validator( $fixture, $kind, $root, '--check' );
            is( $check->{returncode}, 2, 'check mode reports drift' )
              or diag $check->{stdout} . $check->{stderr};
            is_deeply( files_under($root), $before,
                'check mode rewrites nothing' );

            my $format = run_validator( $fixture, $kind, $root, '--format' );
            is( $format->{returncode}, 2,
                'format mode reports rewritten drift' )
              or diag $format->{stdout} . $format->{stderr};
            unlike( slurp($source), qr/UNFORMATTED/,
                'format removes the marker' );

            my $clean = run_validator( $fixture, $kind, $root );
            is( $clean->{returncode}, 0, 'clean source passes default check' )
              or diag $clean->{stdout} . $clean->{stderr};
        };
    }
};

subtest 'strict rejects missing optional tools' => sub {
    my $fixture = build_fixture();
    my $root    = "$fixture->{base}/source";
    make_path($root);
    write_file( "$root/sample.sh", "#!/bin/sh\nexit 0\n" );
    unlink "$fixture->{bin}/shfmt"
      if -e "$fixture->{bin}/shfmt" || -l "$fixture->{bin}/shfmt";

    is( run_validator( $fixture, 'shell', $root )->{returncode},
        0, 'missing optional tool is a normal skip' );
    is( run_validator( $fixture, 'shell', $root, '--strict' )->{returncode},
        2, 'strict mode fails on a missing optional tool' );
    my @logs = dir_entries("$fixture->{logs}");
    my $found_skip =
      grep { index( slurp("$fixture->{logs}/$_"), '[SKIP] shfmt' ) >= 0 } @logs;
    ok( $found_skip, 'skip is recorded in the log' );
};

subtest 'predictable legacy symlinks are not followed' => sub {
    my $fixture = build_fixture();
    for my $case (
        [ 'perl', 'sample.pl', "# UNFORMATTED\nuse strict; use warnings;\n" ],
        [ 'make', 'Makefile',  "# UNFORMATTED\nall:\n\t\@true\n" ],
      )
    {
        my ( $kind, $name, $content ) = @$case;
        subtest $kind => sub {
            my $root = "$fixture->{base}/legacy-$kind";
            make_path($root);
            write_file( "$root/$name", $content );
            my $victim = "$fixture->{base}/victim-$kind";
            write_file( $victim, 'preserve' );

            my $process = spawn_command(
                cmd => [
                    '/bin/sh',
                    '-c',
                    'printf "%s\n" "$$"; read -r ready;'
                      . ' exec /bin/sh "$1" --check "$2"',
                    'driver',
                    "$REPO/tests-format/validate-$kind.sh",
                    $root,
                ],
                env => $fixture->{env},
            );
            my ( $pid_line, $remaining ) = read_line( $process->{out}, 20 );
            ok( defined $pid_line, 'validator reported its pid' )
              or return;
            my $pid = trim($pid_line);

            for my $legacy ( "validate-$kind-$pid.log",
                "validate-$kind-fails-$pid.txt",
                "unformatted-$kind-$pid.txt", )
            {
                unlink "$fixture->{logs}/$legacy"
                  if -e "$fixture->{logs}/$legacy"
                  || -l "$fixture->{logs}/$legacy";
                symlink( $victim, "$fixture->{logs}/$legacy" )
                  or die "cannot create $legacy: $!";
            }
            print { $process->{in} } "\n";
            close $process->{in};

            my $result = collect_output( $process, 20, stdout => $remaining );
            is( $result->{returncode}, 2, 'drift is still reported' )
              or diag $result->{stderr};
            is( slurp($victim), 'preserve', 'symlink target is untouched' );
        };
    }
};

subtest 'strict rejects unloadable Perl modules' => sub {
    my $fixture = build_fixture();
    my $root    = "$fixture->{base}/perl-modules";
    make_path($root);
    write_file( "$root/sample.pl",
        "use ToolingFixture::DeliberatelyMissing;\n" );

    is( run_validator( $fixture, 'perl', $root )->{returncode},
        0, 'missing module is a normal skip' );
    is( run_validator( $fixture, 'perl', $root, '--strict' )->{returncode},
        2, 'strict mode fails on an unloadable module' );
};

subtest 'make execution is opt in' => sub {
    my $fixture = build_fixture();
    my $root    = "$fixture->{base}/make-source";
    make_path($root);
    write_file( "$root/Makefile", "all:\n\t\@true\n" );
    my $marker = "$fixture->{base}/make-executed";
    write_file( "$fixture->{bin}/bmake", "#!/bin/sh\n: > '$marker'\n" );
    chmod 0755, "$fixture->{bin}/bmake"
      or die "cannot chmod bmake mock: $!";

    is( run_validator( $fixture, 'make', $root )->{returncode},
        0, 'default validation passes' );
    ok( !-e $marker, 'make is not executed by default' );
    is(
        run_validator( $fixture, 'make', $root, '--make-dry-run' )
          ->{returncode},
        0,
        'opted-in dry run passes'
    );
    ok( -e $marker, '--make-dry-run executes the trusted Makefile' );
};

subtest 'install accepts destination with spaces' => sub {
    my $fixture = build_fixture();
    my $root    = "$fixture->{base}/installation";
    make_path($root);
    write_file( "$root/Makefile", slurp("$REPO/Makefile") );
    make_path("$root/scripts");
    write_file(
        "$root/scripts/manage-install.sh",
        slurp("$REPO/scripts/manage-install.sh")
    );
    write_file( "$root/fixture.bash", "#!/bin/bash\nexit 0\n" );
    my $install = find_command('install');
    ok( defined $install, 'install is installed' ) or return;
    symlink( $install, "$fixture->{bin}/install" )
      or die "cannot link install: $!";
    my $destination = "$root/with spaces";
    my $make        = find_command('make');
    ok( defined $make, 'make is installed' ) or return;

    my $result = run_command(
        cmd => [
            $make,                         'install-debian',
            'DEBIAN_SCRIPTS=fixture.bash', "BINDIR=$destination",
        ],
        cwd     => $root,
        env     => $fixture->{env},
        timeout => 30,
    );
    is( $result->{returncode}, 0, 'installation succeeds' )
      or diag $result->{stderr};
    ok( -f "$destination/fixture",
        'installed name omits the source extension' );
};

subtest
'POSIX installer replaces existing scripts and preserves later edits on uninstall'
  => sub {
    my $make = find_command('make');
    plan skip_all => 'make is required' unless $make;
    my $stage = new_tempdir('managed-install-');
    my $bin   = "$stage/bin";
    make_path($bin);
    my @options = (
        "BINDIR=$bin",
        'DEBIAN_SCRIPTS=debian/clean-logs.bash debian/sync-website.bash'
    );
    my $run = sub {
        my (@args) = @_;
        return run_command(
            cmd     => [ $make, @args, @options ],
            cwd     => $REPO,
            timeout => 30
        )->{returncode};
    };
    write_file( "$bin/sync-website", "manual\n" );
    is( $run->('install-debian'), 0, 'replaces an untracked command' );
    is(
        slurp("$bin/sync-website"),
        slurp("$REPO/debian/sync-website.bash"),
        'published repository contents'
    );
    write_file( "$bin/sync-website", "operator edit\n" );
    is( $run->('install-debian'), 0, 'replaces a modified tracked command' );
    is(
        slurp("$bin/sync-website"),
        slurp("$REPO/debian/sync-website.bash"),
        'restored repository contents'
    );
    is(
        $run->( 'install-openbsd', 'OPENBSD_SCRIPTS=openbsd/sync-website.ksh' ),
        0,
        'another platform takes over the shared command'
    );
    is( $run->('uninstall-debian'), 0, 'previous owner uninstalls cleanly' );
    is(
        slurp("$bin/sync-website"),
        slurp("$REPO/openbsd/sync-website.ksh"),
        'previous owner leaves the replacement installed'
    );
    is( $run->('install-debian'), 0, 'ownership transfers back to Debian' );
    write_file( "$bin/sync-website", "operator edit\n" );
    isnt( $run->('uninstall-debian'), 0, 'reports preserved modifications' );
    ok( !-e "$bin/clean-logs", 'managed unmodified entry removed' );
    is(
        slurp("$bin/sync-website"),
        "operator edit\n",
        'locally changed file retained'
    );
  };

subtest 'failed install record publication restores the previous command' =>
  sub {
    my $make = find_command('make');
    my $mv   = find_command('mv');
    plan skip_all => 'make and mv are required' unless $make && $mv;
    my $stage  = new_tempdir('install-record-failure-');
    my $source = "$stage/sample.bash";
    my $bin    = "$stage/bin";
    my $mock   = "$stage/mock";
    make_path($mock);
    my @install =
      ( $make, 'install-debian', "DEBIAN_SCRIPTS=$source", "BINDIR=$bin" );
    write_file( $source, "#!/bin/bash\nprintf old\n" );
    my $baseline = run_command( cmd => \@install, cwd => $REPO, timeout => 30 );
    is( $baseline->{returncode}, 0, 'baseline command is installed' )
      or return;
    write_file( $source, "#!/bin/bash\nprintf new\n" );
    my $real_mv = $mv;
    $real_mv =~ s/'/'"'"'/g;
    write_file( "$mock/mv",
            "#!/bin/sh\n"
          . "case \$3 in */.scripts-install/debian/sample) exit 1 ;; esac\n"
          . "exec '$real_mv' \"\$@\"\n" );
    chmod 0755, "$mock/mv" or die "cannot chmod mv mock: $!";
    my $failure = run_command(
        cmd     => \@install,
        cwd     => $REPO,
        env     => env_with( PATH => "$mock:$ENV{PATH}" ),
        timeout => 30
    );
    isnt( $failure->{returncode}, 0, 'record write failure is reported' );
    is(
        slurp("$bin/sample"),
        "#!/bin/bash\nprintf old\n",
        'previous command bytes survive the failed install'
    );
    write_file( "$mock/mv", <<'SH' );
#!/bin/sh
"$REAL_MV" "$@" || exit 1
case "$2" in */.scripts-stage.*/program) exit 1 ;; esac
SH
    my $interrupted = run_command(
        cmd     => \@install,
        cwd     => $REPO,
        env     => env_with( PATH => "$mock:$ENV{PATH}", REAL_MV => $mv ),
        timeout => 30,
    );
    isnt( $interrupted->{returncode}, 0, 'interrupted after program rename' );
    is(
        slurp("$bin/sample"),
        "#!/bin/bash\nprintf old\n",
        'restored before record commit'
    );
    mkdir "$bin/.scripts-stage.pending" or die "mkdir: $!";
    my $blocked = run_command( cmd => \@install, cwd => $REPO, timeout => 30 );
    isnt( $blocked->{returncode}, 0, 'stale publication requires review' );
    rmdir "$bin/.scripts-stage.pending" or die "rmdir: $!";
    my $retry = run_command( cmd => \@install, cwd => $REPO, timeout => 30 );
    is( $retry->{returncode}, 0, 'the install can be retried safely' );
  };

subtest 'shell validator reports find and shfmt errors' => sub {
    my $fixture = build_fixture();
    my $root    = "$fixture->{base}/with spaces";
    make_path($root);
    write_file( "$root/valid file.sh", "#!/bin/sh\nexit 0\n" );
    my $formatter = "$fixture->{bin}/shfmt";
    write_file( $formatter, "#!/bin/sh\nexit 1\n" );
    chmod 0755, $formatter or die "cannot chmod formatter mock: $!";
    is( run_validator( $fixture, 'shell', $root )->{returncode},
        2, 'shfmt failure is an issue' );
    my $find = "$fixture->{bin}/find";
    unlink $find or die "cannot unlink find mock: $!";
    write_file( $find, "#!/bin/sh\nexit 1\n" );
    chmod 0755, $find or die "cannot chmod find mock: $!";
    is( run_validator( $fixture, 'shell', $root )->{returncode},
        2, 'incomplete discovery is a failure' );
};

subtest 'AI CLI and xerj platform commands install and uninstall' => sub {
    my $make = find_command('make');
    my $bash = find_command('bash');
    plan skip_all => 'make and bash are required' unless $make && $bash;
    for my $platform (qw(debian secureblue)) {
        my $stage = new_tempdir("${platform}-install-");
        my $home  = "$stage/home";
        make_path($home);
        my %options = (
            cwd     => $REPO,
            env     => env_with( HOME => $home ),
            timeout => 30,
        );
        my @package = ( "DESTDIR=$stage", 'PREFIX=/usr/local' );
        my $install = run_command( %options,
            cmd => [ $make, "install-$platform", @package ] );
        is( $install->{returncode}, 0, "$platform staged install succeeds" )
          or diag $install->{stdout} . $install->{stderr};
        my @commands =
          map { "$stage/usr/local/bin/$_" } qw(update-ai-clis update-xerj);
        my @helpers =
          map { "$stage/usr/local/bin/$_" }
          qw(ensure-runtime-command update-ai-clis-linux release-verify xerj-clients xerj-config);

        if ( $platform eq 'debian' ) {
            push @helpers, "$stage/usr/local/bin/simplex-recovery",
              "$stage/usr/local/bin/isolated-build",
              "$stage/usr/local/bin/simplex-relay-check";
        }
        ok( -x $_, "$_ is staged beside its caller" ) for @helpers;

        for my $command (@commands) {
            ok( -x $command, "$command is executable" );
            next unless is_linux();
            my $help =
              run_command( %options, cmd => [ $bash, $command, '--help' ] );
            is( $help->{returncode}, 0, "$command accepts --help" )
              or diag $help->{stdout} . $help->{stderr};
            like( $help->{stdout}, qr/\bswival\b/,
                "$command advertises the Swival selector" );
        }
        if ( is_linux() ) {
            my $invalid = run_command( %options,
                cmd => [ $bash, $commands[1], 'codex', 'invalid-agent' ], );
            is( $invalid->{returncode},
                2, "$platform xerj rejects an invalid selection" )
              or diag $invalid->{stdout} . $invalid->{stderr};
        }
        my $uninstall = run_command( %options,
            cmd => [ $make, "uninstall-$platform", @package ] );
        is( $uninstall->{returncode}, 0, "$platform staged uninstall succeeds" )
          or diag $uninstall->{stdout} . $uninstall->{stderr};
        ok( !-e $_, "$_ was removed" ) for @commands, @helpers;
    }
};

subtest 'tests-format manages a staged login profile' => sub {
    my $stage = new_tempdir('tests-format-install-');
    my $make  = find_command('make');
    ok( defined $make, 'make is installed' ) or return;
    my $directory = '/opt/developer tools/[scripts]';
    my $profile   = "$stage/etc/profile.d/scripts-tests-format.sh";
    my @options   = (
        "DESTDIR=$stage",
        "TESTS_FORMAT_DIR=$directory",
        'TESTS_FORMAT_PROFILE_DIR=/etc/profile.d',
        'TESTS_FORMAT_LINKS=1',
    );

    my $result = run_command(
        cmd     => [ $make, 'install-tests-format', @options ],
        cwd     => $REPO,
        timeout => 30,
    );
    is( $result->{returncode}, 0, 'staged installation succeeds' )
      or do { diag $result->{stderr}; return; };
    ok( -x "$stage$directory/validate-shell", 'validator is installed' );
    ok( -f $profile, 'profile is installed under DESTDIR' );
    my $link = "$stage/usr/local/bin/validate-shell";
    is( readlink($link), "$directory/validate-shell",
        'compatibility link targets the final directory' );

    my $source_dir = "$stage/sources";
    write_file( "$source_dir/example.c",  "int example;\n" );
    write_file( "$source_dir/Example.hs", "module Example where\n" );
    for my $tool (qw(clang-format clang-tidy fourmolu)) {
        my $name = "$tool-all";
        my $yaml = $tool eq 'fourmolu' ? "$name.yaml" : "$tool.yaml";
        my $mock = write_file( "$stage/$tool", <<'SH' );
#!/bin/sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -style=file:*|--config-file=*) config=${1#*=}; config=${config#file:}; break ;;
        --config) config=$2; break ;;
    esac
    shift
done
[ "${config:-}" = "$EXPECTED_CONFIG" ] && cmp "$config" "$SOURCE_CONFIG" &&
    : >"$MOCK_CALLED"
SH
        chmod oct('755'), $mock or die "cannot make $mock executable: $!";
        my $command = "$stage$directory/$name";
        my $alias   = "$stage/$name";
        symlink( $command, $alias ) or die "cannot create $alias: $!";
        my $source_config    = "$REPO/tests-format/$yaml";
        my $installed_config = abs_path("$stage$directory/config/$name");
        my @invocations      = (
            [ source    => "$REPO/tests-format/$name.sh", $source_config ],
            [ installed => $command,                      $installed_config ],
            [ symlink   => $alias,                        $installed_config ],
        );

        for my $invocation (@invocations) {
            my ( $mode, $entry, $expected ) = @$invocation;
            my $marker = "$stage/$tool-$mode.called";
            my $format = run_command(
                cmd => [ $entry, $source_dir ],
                env => env_with(
                    PATH              => "$stage:$ENV{PATH}",
                    C_FORMAT_STANDARD => 'c23',
                    EXPECTED_CONFIG   => $expected,
                    SOURCE_CONFIG     => $source_config,
                    MOCK_CALLED       => $marker,
                ),
                timeout => 30,
            );
            is( $format->{returncode}, 0, "$name runs in $mode mode" )
              or diag $format->{stdout} . $format->{stderr};
            ok( -f $marker, "$name uses the bundled YAML in $mode mode" );
        }
    }

    $result = run_command(
        cmd => [
            '/bin/sh', '-eu', '-c',
            'PATH=/bin:/usr/bin; . "$1"; . "$1"; printf "%s\\n" "$PATH"',
            'sh', $profile,
        ],
        timeout => 30,
    );
    is( $result->{returncode}, 0, 'profile can be sourced twice' );
    is( $result->{stdout}, "/bin:/usr/bin:$directory\n",
        'profile appends the final directory once' );

    $result = run_command(
        cmd     => [ $make, 'uninstall-tests-format', @options ],
        cwd     => $REPO,
        timeout => 30,
    );
    is( $result->{returncode}, 0, 'staged uninstall succeeds' )
      or diag $result->{stderr};
    ok( !-e $profile, 'uninstall removes the managed profile' );
    ok( !-l $link,    'uninstall removes the managed compatibility link' );
    ok( !-d "$stage$directory/config",
        'uninstall removes the config directory' );

    write_file( $profile, "# unrelated profile\n" );
    write_file( $link,    "unrelated command\n" );
    $result = run_command(
        cmd     => [ $make, 'uninstall-tests-format', @options ],
        cwd     => $REPO,
        timeout => 30,
    );
    is( $result->{returncode}, 0, 'uninstall skips unmanaged paths' );
    is( slurp($profile), "# unrelated profile\n", 'user profile is preserved' );
    is( slurp($link),    "unrelated command\n",   'user command is preserved' );
};

subtest 'help renders from the install helper' => sub {
    my $fixture = build_fixture();
    my $root    = "$fixture->{base}/help";
    make_path($root);
    write_file( "$root/Makefile", slurp("$REPO/Makefile") );
    make_path("$root/scripts");
    write_file(
        "$root/scripts/manage-install.sh",
        slurp("$REPO/scripts/manage-install.sh")
    );
    my $make = find_command('make');
    ok( defined $make, 'make is installed' ) or return;

    my $result = run_command(
        cmd     => [ $make, 'help' ],
        cwd     => $root,
        env     => $fixture->{env},
        timeout => 30,
    );
    is( $result->{returncode}, 0, 'help succeeds' )
      or diag $result->{stderr};
    like(
        $result->{stdout},
        qr/Usage: make \[target\]/,
        'usage line is present'
    );
    like( $result->{stdout}, qr/install-tests-format/,
        'help lists install targets' );
};

subtest 'shell install restores attribute after copy failure' => sub {
    my $fixture = build_fixture();
    my $root    = "$fixture->{base}/shell-installation";
    make_path($root);
    write_file( "$root/Makefile", slurp("$REPO/Makefile") );
    make_path("$root/scripts");
    write_file(
        "$root/scripts/manage-install.sh",
        slurp("$REPO/scripts/manage-install.sh")
    );
    my $destination = "$root/bash config";
    make_path($destination);
    my $marker = "$fixture->{base}/chattr-calls";
    write_file( "$fixture->{bin}/chattr",
        "#!/bin/sh\nprintf '%s\\n' \"\$1\" >> '$marker'\n" );
    chmod 0755, "$fixture->{bin}/chattr"
      or die "cannot chmod chattr mock: $!";
    write_file( "$fixture->{bin}/install", "#!/bin/sh\nexit 1\n" );
    chmod 0755, "$fixture->{bin}/install"
      or die "cannot chmod install mock: $!";
    my $make = find_command('make');
    ok( defined $make, 'make is installed' ) or return;

    my $result = run_command(
        cmd => [
            $make,                 'install-shell-bash',
            'BASH_CONF_FILES=bad', "BASH_CONF_DST_DIR=$destination",
        ],
        cwd     => $root,
        env     => $fixture->{env},
        timeout => 30,
    );
    isnt( $result->{returncode}, 0, 'copy failure fails the target' );
    is_deeply(
        [ split /\n/, slurp($marker) ],
        [ '-i',       '+i' ],
        'immutable attribute is restored after failure'
    );
};

subtest 'installed shell migrates Linuxbrew mbake once' => sub {
    my $bash = find_command('bash');
    plan skip_all => 'Linux with Bash and system Python required'
      unless is_linux() && $bash && -x '/usr/bin/python3';
    my $stage   = new_tempdir('shell-pipx-');
    my %options = (
        cwd     => $REPO,
        env     => env_with( HOME => $stage ),
        timeout => 30,
    );
    my $install = run_command(
        %options,
        cmd => [
            find_command('make'), 'install-shell',
            "DESTDIR=$stage",     'BASH_CONF_DST_DIR=/shell'
        ],
    );
    is( $install->{returncode}, 0, 'shell helpers staged' ) or return;
    my $probe = <<'BASH';
set -eu
unset PIPX_DEFAULT_PYTHON
venv_root="$HOME/custom venvs"
link="$venv_root/mbake/bin/python"
mkdir -p "${link%/*}"
sysupgrade() { :; }
update-krohnkite() { :; }
update-arti-oniux() { :; }
update-lyrebird() { :; }
update-xd-torrent() { :; }
update-perl-modules() { :; }
pipx() {
    case "$*" in
        'environment --value PIPX_LOCAL_VENVS') echo "$venv_root" ;;
        'reinstall mbake --python /usr/bin/python3')
            echo reinstall >> "$HOME/calls"
            if [[ ${fail:-} ]]; then return 42; fi
            ln -sfn /usr/bin/python3 "$link" ;;
        upgrade-all) echo upgrade >> "$HOME/calls" ;;
        *) return 99 ;;
    esac
}
source "$HOME/shell/aliases.bash"
source "$HOME/shell/environment.bash"
[[ $PIPX_DEFAULT_PYTHON == /usr/bin/python3 ]]
sysupgrade-all
ln -s /var/home/linuxbrew/.linuxbrew/opt/python/bin/python3 "$link"
sysupgrade-all
sysupgrade-all
ln -sfn /home/linuxbrew/.linuxbrew/opt/python/bin/python3 "$link"
fail=1
if sysupgrade-all; then exit 1; else [[ $? == 42 ]]; fi
export PIPX_DEFAULT_PYTHON=/custom/python
source "$HOME/shell/environment.bash"
[[ $PIPX_DEFAULT_PYTHON == /custom/python ]]
sysupgrade-all
BASH
    my $result =
      run_command( %options, cmd => [ $bash, '--norc', '-c', $probe ], );
    is( $result->{returncode}, 0, 'upgrade propagates migration errors' )
      or diag $result->{stdout} . $result->{stderr};
    is_deeply(
        [ split /\n/, slurp("$stage/calls") ],
        [qw(upgrade reinstall upgrade upgrade reinstall upgrade)],
        'only Linuxbrew mbake with system default triggers reinstall'
    );
};

subtest 'shell staging skips attributes and protects local edits' => sub {
    my $stage = new_tempdir('shell-stage-');
    my $make  = find_command('make');
    my $live  = "$stage/home";
    my $file  = "$stage/pkg$live/aliases.bash";
    make_path($live);
    write_file( "$live/aliases.bash", "live\n" );
    write_file( "$stage/chattr",      "#!/bin/sh\nexit 88\n" );
    chmod 0755, "$stage/chattr" or die "chmod: $!";
    my $invoke = sub {
        my ($target) = @_;
        return run_command(
            cmd => [
                $make,                $target,
                "DESTDIR=$stage/pkg", "BASH_CONF_DST_DIR=$live"
            ],
            env     => env_with( PATH => "$stage:$ENV{PATH}" ),
            cwd     => $REPO,
            timeout => 30,
        )->{returncode};
    };
    is( $invoke->('install-shell'), 0, 'staging succeeds without chattr' );
    ok( -f $file, 'shell helper installed in stage' );
    write_file( $file, "local\n" );
    isnt( $invoke->('uninstall-shell'), 0, 'modification reported' );
    is( slurp($file),                "local\n", 'modified file preserved' );
    is( slurp("$live/aliases.bash"), "live\n",  'live tree unchanged' );
    ok( !-e "$stage/pkg$live/environment.bash", 'unchanged helper removed' );
};

subtest 'developer tools preserve changed commands and configuration' => sub {
    my $stage = new_tempdir('tools-stage-');
    my @make  = (
        find_command('make'),      "DESTDIR=$stage",
        'TESTS_FORMAT_DIR=/tools', 'TESTS_FORMAT_PROFILE_DIR=/login'
    );
    my $run = sub {
        my ($target) = @_;
        return run_command(
            cmd     => [ @make, $target ],
            cwd     => $REPO,
            timeout => 30
        )->{returncode};
    };
    is( $run->('install-tests-format'), 0, 'tools installed' );
    my @files = (
        "$stage/tools/validate-shell", "$stage/tools/config/clang-format-all"
    );
    push @files, "$stage/login/scripts-tests-format.sh";
    write_file( $_, "edited\n" ) for @files;
    isnt( $run->('uninstall-tests-format'), 0, 'drift reported' );
    is( slurp($_), "edited\n", 'changed file survives' ) for @files;
};

subtest 'Python is confined to the Relay helper' => sub {
    my @files = find_files( $REPO, qr{\.py\z} );
    is_deeply(
        \@files,
        ['debian/simplex-relay-check.py'],
        'only the Relay migration checker uses Python'
    );
};

subtest 'install loop stops at first failure' => sub {
    my $fixture = build_fixture();
    my $make    = find_command('make');
    ok( defined $make, 'make is installed' ) or return;
    my $root = "$fixture->{base}/installation";
    make_path( $root, "$root/with spaces" );
    write_file( "$root/bad.bash",   "#!/bin/bash\nexit 0\n" );
    write_file( "$root/later.bash", "#!/bin/bash\nexit 0\n" );
    write_file( "$root/Makefile",   slurp("$REPO/Makefile") );
    make_path("$root/scripts");
    write_file(
        "$root/scripts/manage-install.sh",
        slurp("$REPO/scripts/manage-install.sh")
    );
    my $marker = "$fixture->{base}/late-install";
    write_file( "$fixture->{bin}/install",
            "#!/bin/sh\n"
          . "[ \"\$1\" = -d ] && exit 0\n"
          . "[ \"\$3\" = bad.bash ] && exit 1\n"
          . ": > '$marker'\n" );
    chmod 0755, "$fixture->{bin}/install"
      or die "cannot chmod install mock: $!";

    my $result = run_command(
        cmd => [
            $make,
            'install-debian',
            'DEBIAN_SCRIPTS=bad.bash later.bash',
            'BINDIR=' . "$root/with spaces",
        ],
        cwd     => $root,
        env     => $fixture->{env},
        timeout => 30,
    );
    isnt( $result->{returncode}, 0, 'installation failure is propagated' );
    ok( !-e $marker, 'a later success does not hide installation failure' );
};

done_testing();
