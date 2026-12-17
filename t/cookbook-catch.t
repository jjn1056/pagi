use strict;
use warnings;
use Test2::V0;
use FindBin;
use Future;

plan skip_all => 'cookbook recipes use Perl 5.40' if $] < 5.040;

open my $fh, '<', "$FindBin::Bin/../lib/PAGI/Cookbook.pod" or die "Cookbook.pod: $!";
my $pod = do { local $/; <$fh> };
my ($recipe) = $pod =~ /^=head2 Handling one failure category\n(.*?)^=head2 /ms
    or die "Missing category recipe";
my ($code, $log) = $recipe =~ /^(    use .*?)\n\n(?=\S)/msg;
die "Missing logging example" unless $log;
eval $code . "\n" . 'async sub log_report ($report, $send) {' . $log . "\n}";
die $@ if $@;

sub Local::Report::stream { $_[0]{stream} }
sub Local::Report::mark_interrupted {
    my ($report, $reason) = @_;
    $report->{reason} = $reason;
    return $report->{record};
}

my $report = bless { stream => Future->new, record => Future->new }, 'Local::Report';
my $work = deliver_report($report, sub { die "unexpected send" });
$report->{stream}->fail("lost peer\n", 'pagi.disconnected', 'client_closed', 'extra detail');
is $report->{reason}, 'client_closed', 'pass the reason to the report';
ok !$work->is_ready, 'await the interruption record';
$report->{record}->done;
ok $work->is_done, 'the handler recovered';

$report->{record} = Future->fail("audit failed\n", 'storage', 42);
is [deliver_report($report, sub {})->failure], ["audit failed\n", 'storage', 42],
    'a failure in the handler reaches the caller';
for my $error (["database error\n", 'db', 7], ["plain error\n"]) {
    $report->{stream} = Future->fail(@$error);
    is [deliver_report($report, sub {})->failure], $error, 'unmatched failure passes through';
}

my @failure = ("lost peer\n", 'pagi.disconnected', 'client_closed', 'extra detail');
$report->{stream} = Future->fail(@failure);
my @warnings;
local $SIG{__WARN__} = sub { push @warnings, @_ };
is [log_report($report, sub {})->failure], \@failure, 'logging preserves the full failure';
is \@warnings, ["Report interrupted: client_closed\n"], 'log only the reason';
done_testing;
