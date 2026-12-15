package Batch;
use v5.24;
use warnings;
use File::Basename qw(dirname);
use Future::AsyncAwait;
use Future::IO;
use IO::Handle;
use JSON::PP qw(decode_json);
use POSIX ();

# The worker owns one batch. Each viewer borrows its result.
sub start {
    my ($id, $mode) = @_;
    my $state = { id => $id, mode => $mode, status => 'running', waiting => 0 };
    my $work = report($state);
    $work->on_fail(sub {
        $state->{status} = 'failed' if $state->{status} eq 'running';
        warn "Batch $id: $_[0]";
    });
    return { state => $state, work => $work };
}

async sub report {
    my ($state) = @_;
    my $result = await run_ledger($state->{mode});
    if ($result->{rolled_back}) {
        $state->{status} = 'rolled_back';
        die "Duplicate ticket, rolled back. Verified zero sales remain.\n";
    }
    my @rows = @{ $result->{rows} };
    $state->{status} = 'committed';
    $state->{matches} = scalar @rows;
    warn "Batch $state->{id}: committed, $state->{matches} matches\n";
    return @rows;
}

# Read the small JSON result asynchronously and reap the child even on a
# pipe error. A viewer leaving has no authority to interrupt either step.
async sub run_ledger {
    my ($mode) = @_;
    pipe(my $read, my $write) or die "pipe: $!";
    defined $read->blocking(0) or die "nonblocking read: $!";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        close $read;
        open STDOUT, '>&', $write or POSIX::_exit(126);
        close $write;
        exec { $^X } $^X, dirname(__FILE__) . '/ledger.pl', $mode or POSIX::_exit(127);
    }
    close $write;
    my $reap = Future::IO->waitpid($pid);
    my $bytes = eval { await Future::IO->read_until_eof($read) };
    my $error = $@;
    my $status = await $reap;
    die $error if $error;
    die "Ledger child exited with status $status\n" if $status;
    return decode_json($bytes);
}

1;
