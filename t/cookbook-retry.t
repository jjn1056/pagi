#!/usr/bin/env perl
use strict;
use warnings;
use Test2::V0;
use FindBin;
use Future;

plan skip_all => 'cookbook recipes use Perl 5.40' if $] < 5.040;

open my $fh, '<', "$FindBin::Bin/../lib/PAGI/Cookbook.pod" or die "Cookbook.pod: $!";
my $pod = do { local $/; <$fh> };
my ($code) = $pod =~ /^=head2 Retrying a read-only lookup\n.*?^(    use v5\.40;.*?^    \})$/ms
    or die "Missing retry recipe";
eval $code;
die $@ if $@;

sub Local::Connection::is_connected { !$_[0]{gone} }
my $conn = bless {}, 'Local::Connection';
my $pending = Future->new;
my $calls = 0;
my $cache = sub { ++$calls; Future->done(0) };
my $result = fetch($conn, sub { $pending }, $cache);
is $calls, 0, 'wait for the primary lookup';
$pending->fail("unavailable\n", 'offline');
is scalar $result->get, 0, 'a zero price is a successful result';
is $calls, 1, 'one fallback after an offline failure';

my $failed = fetch($conn, sub { Future->fail("bad SKU\n", 'invalid') }, $cache);
like scalar $failed->failure, qr/bad SKU/, 'propagate unrelated failures';
is $calls, 1, 'no fallback for an invalid SKU';

my $offline = sub { Future->fail("unavailable\n", 'offline') };
my $exhausted = fetch($conn, $offline, $offline, sub { Future->fail("last source\n", 'offline') });
like scalar $exhausted->failure, qr/last source/, 'propagate the last failure when out of sources';

$pending = Future->new;
$result = fetch($conn, sub { $pending }, $cache);
$conn->{gone} = 1;
$pending->fail("unavailable\n", 'offline');
ok $result->is_done, 'stop between attempts when the client leaves';
is $calls, 1, 'no new lookup after disconnect';
done_testing;
