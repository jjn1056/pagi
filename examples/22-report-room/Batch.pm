package Batch;
use v5.40;
use Future::AsyncAwait;

# The worker owns one batch. Each viewer borrows its result.
sub start ($id, $mode) {
    my $state = { id => $id, mode => $mode, status => 'running', waiting => 0 };
    my $work = report($state);
    $work->on_fail(sub ($error, @) {
        $state->{status} = 'failed' if $state->{status} eq 'running';
        warn "Batch $id: $error";
    });
    return { state => $state, work => $work };
}

async sub report ($state) {
    my $result = await run_ledger($state->{mode});
    if ($result->{rolled_back}) {
        $state->{status} = 'rolled_back';
        die "Duplicate ticket, rolled back. Verified zero sales remain.\n";
    }
    my @rows = $result->{rows}->@*;
    $state->{status} = 'committed';
    $state->{matches} = scalar @rows;
    warn "Batch $state->{id}: committed, $state->{matches} matches\n";
    return @rows;
}

async sub run_ledger ($mode) {
    require Future::IO::Function;
    my $pool = Future::IO::Function->new(max_workers => 1, code => \&ledger);
    my $result = $pool->call(args => [$mode]);
    # Let this batch finish and collect its child, even if the call fails.
    await $pool->stop;
    return await $result;
}

# Only the child opens SQLite and sleeps between inserts.
sub ledger ($mode) {
    alarm 20;
    require DBI;
    my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
        { RaiseError => 1, PrintError => 0 });
    $db->do('CREATE TABLE sales (ticket INTEGER PRIMARY KEY, cents INTEGER)');

    $db->begin_work;
    try {
        $db->do('INSERT INTO sales VALUES (101, 1200)');
        sleep 6;
        my $ticket = $mode eq 'fail' ? 101 : 102;
        $db->do('INSERT INTO sales VALUES (?, 1850)', undef, $ticket);
        $db->commit;
    } catch ($error) {
        $db->rollback;
        die $error unless $mode eq 'fail' && $error =~ /UNIQUE constraint failed/;
        my ($left) = $db->selectrow_array('SELECT COUNT(*) FROM sales');
        die "Rollback left $left rows\n" if $left;
        return { rolled_back => 1 };
    }

    # The same two sales commit in both cases. Only the report filter changes.
    my $minimum = $mode eq 'empty' ? 2000 : 0;
    my $rows = $db->selectall_arrayref(
        'SELECT ticket, cents FROM sales WHERE cents >= ? ORDER BY ticket',
        { Slice => {} }, $minimum);
    return { rows => $rows };
}

1;
