#!/usr/bin/env perl
use strict;
use warnings;
use Net::OpenSSH;
use Net::Telnet;
use IO::Handle;
use JSON;

# === 設定 ===
my @hosts = @ARGV && @ARGV > 0 ? @ARGV : ('aleaf1');
my $user  = $ENV{SRL_USER} // 'admin';
my $pass  = $ENV{SRL_PASS} // 'NokiaSrl1!';
my $ssh_timeout = 15;
my $tn_timeout  = 15;

# A:admin@HOST# 形式のプロンプト
my $prompt_re = qr/(?:^|\n)[A-Z]:[^@]+@[^#]+#\s*$/s;

sub collect_show_version {
    my ($host) = @_;
    my %result = ( host => $host, ok => JSON::false, error => undef, output => undef );

    my %ssh_opts = (
        user => $user,
        password => $pass,
        timeout => $ssh_timeout,
        master_opts => [
            -o => 'StrictHostKeyChecking=no',
            -o => 'UserKnownHostsFile=/dev/null',
            -o => 'ServerAliveInterval=10',
            -o => 'ServerAliveCountMax=3',
        ],
    );
    my $ssh = Net::OpenSSH->new($host, %ssh_opts);
    if ($ssh->error) { $result{error} = "SSH connect failed: ".$ssh->error; return \%result; }

    # ---- 対話(PTY)で sr_cli を操作 ----
    my ($pty, $pid) = $ssh->open2pty({ stderr_to_stdout => 1 });
    if (!$pty) { $result{error} = "open2pty failed: ".$ssh->error; goto FALLBACK; }

    my $fh = IO::Handle->new();
    unless ($fh->fdopen(fileno($pty), "r+")) {
        $result{error} = "fdopen on PTY failed: $!"; goto FALLBACK;
    }
    select((select($fh), $| = 1)[0]);

    my $tn = Net::Telnet->new(
        -fhopen                  => $fh,
        -telnetmode              => 0,
        -timeout                 => $tn_timeout,
        -binmode                 => 1,
        -cmd_remove_mode         => 1,
        -errmode                 => 'return',
        -prompt                  => $prompt_re,
        -input_record_separator  => "\n",
        -output_record_separator => "\n",
    );
    unless ($tn) { $result{error} = "Net::Telnet->new failed"; goto FALLBACK; }

    # 最初のプロンプト待ち
    my ($pre,$mat) = $tn->waitfor($prompt_re);
    if (!defined $pre) { $result{error} = "initial prompt wait failed: ".($tn->errmsg//'unknown'); goto FALLBACK; }

    # 実行
    my $cmd = 'show version';
    $tn->print($cmd);
    ($pre,$mat) = $tn->waitfor($prompt_re);
    if (!defined $pre) { $result{error} = "command output wait failed: ".($tn->errmsg//'unknown'); goto FALLBACK; }

    # 整形（エコー/空行除去）
    my @lines = split /\r?\n/, $pre;
    shift @lines if @lines && $lines[0] =~ /^\s*\Q$cmd\E\s*$/;
    shift @lines while @lines && $lines[0] =~ /^\s*$/;
    pop   @lines while @lines && $lines[-1] =~ /^\s*$/;
    my $clean = join "\n", @lines;

    $result{ok}     = JSON::true;
    $result{output} = $clean;
    return \%result;

FALLBACK:
    # ---- フォールバック：login shell=sr_cli を前提にコマンド直投げ ----
    my ($out1,$err1) = $ssh->capture2("show version");
    if (!$ssh->error && $? == 0 && $out1) {
        $result{ok}     = JSON::true;
        $result{output} = $out1;
        return \%result;
    }

    $result{error} = ($result{error}//'') . " | fallback failed: cap_err=[".($err1//'')."]";
    return \%result;
}

# 実行
my @reports;
for my $h (@hosts) {
    print "===> $h\n";
    my $r = collect_show_version($h);
    if ($r->{ok}) { print $r->{output} . "\n\n"; }
    else          { print "[ERROR] $r->{error}\n\n"; }
    push @reports, $r;
}
print "--- JSON summary ---\n";
print to_json(\@reports, { pretty => 1, canonical => 1 }), "\n";
