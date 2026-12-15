# This program runs in a child. Even the deliberate pause between
# inserts leaves the web server free to accept and release viewers.
use v5.24;
use warnings;
use DBI;
use JSON::PP qw(encode_json);

alarm 20;
my ($mode) = @ARGV;
my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
    { RaiseError => 1, PrintError => 0 });
$db->do('CREATE TABLE sales (ticket INTEGER PRIMARY KEY, cents INTEGER)');

$db->begin_work;
my $ok = eval {
    $db->do('INSERT INTO sales VALUES (101, 1200)');
    sleep 6;
    my $ticket = $mode eq 'fail' ? 101 : 102;
    $db->do('INSERT INTO sales VALUES (?, 1850)', undef, $ticket);
    $db->commit;
    1;
};
unless ($ok) {
    my $error = $@;
    $db->rollback;
    die $error unless $mode eq 'fail' && $error =~ /UNIQUE constraint failed/;
    my ($left) = $db->selectrow_array('SELECT COUNT(*) FROM sales');
    die "Rollback left $left rows\n" if $left;
    print encode_json({ rolled_back => 1 });
    exit;
}

# The same two sales commit in both cases. Only the report filter changes.
my $minimum = $mode eq 'empty' ? 2000 : 0;
my $rows = $db->selectall_arrayref(
    'SELECT ticket, cents FROM sales WHERE cents >= ? ORDER BY ticket',
    { Slice => {} }, $minimum);
print encode_json({ rows => $rows });
