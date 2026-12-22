use strict;
use warnings;
use Test2::V0;
use FindBin;
use Future::IO;

plan skip_all => 'cookbook recipes use Perl 5.40' if $] < 5.040;
plan skip_all => 'install the report room worker dependencies'
    unless eval { require Future::IO::Function; Future::IO::Function->VERSION('0.002000'); 1 };
plan skip_all => 'worker tests need a backend with waitpid'
    unless eval { require Future::IO::Impl::IOAsync; 1 };

alarm 20;
my $root = "$FindBin::Bin/..";
open my $fh, '<', "$root/lib/PAGI/Cookbook.pod" or die "Cookbook.pod: $!";
my $pod = do { local $/; <$fh> };
my ($recipe) = $pod =~ /^=head2 Running blocking work in a child process\n.*?^(    use v5\.40;.*?^    \})$/ms
    or die "Missing worker recipe";
eval $recipe;
die $@ if $@;

my $file = "$root/examples/22-report-room/index.html";
my $expected = Digest::SHA->new(256)->addfile($file, 'b')->hexdigest;
is file_digest($file)->get, $expected, 'the recipe returns the child result';
ok file_digest("$file/missing")->await->is_failed, 'a failed call survives pool shutdown';

require "$root/examples/22-report-room/Batch.pm";
{
    no warnings qw(redefine once);
    # Keep the actual worker boundary, skip SQLite and the six-second delay.
    local *Batch::ledger = sub { return { pid => $$, mode => $_[0] } };
    my $reply = Batch::run_ledger('sales')->get;
    isnt $reply->{pid}, $$, 'the ledger ran in another process';
    is $reply->{mode}, 'sales', 'the worker received the requested mode';
    is waitpid($reply->{pid}, 1), -1, 'the child was collected before the reply';
}
done_testing;
