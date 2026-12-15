use v5.24;
use warnings;
use Test2::V0;
use FindBin;
use Future;

my %app;
for my $id (qw(06 07 08 12)) {
    next if $id eq '08' && !eval { require JSON::MaybeXS; 1 };
    my ($file) = glob "$FindBin::Bin/../examples/$id-*/app.pl";
    $app{$id} = eval "package Example$id; do \$file" or die "$id: $@ $!";
}

sub response {
    my ($id, $scope, @chunks) = @_;
    my @sent;
    my $call = $app{$id}->({type => 'http', method => 'POST', path => '/', %$scope}, sub {
        die "unexpected request body read\n" unless @chunks;
        my $body = shift @chunks;
        Future->done({type => 'http.request', body => $body, more => @chunks ? 1 : 0});
    }, sub { push @sent, $_[0]; Future->done });
    $call->get;
    return $sent[-1]{body};
}

subtest 'HTTP responses that only need the scope never read a POST body' => sub {
    is response('06', {state => {greeting => 'Hi'}}), 'Hi via shared state';
    is response('07', {extensions => {fullflush => {}}}), "Line 3\n";
    SKIP: {
        skip 'TLS example requires JSON::MaybeXS', 1 unless $app{'08'};
        is response('08', {extensions => {}}), 'Connection is not using TLS';
    }
};

subtest '12 reads form data only when the POST body supplies the text' => sub {
    like response('12', {path => '/echo/path'}), qr/Echo \(from path\)/;
    like response('12', {query_string => 'text=query'}), qr/Echo \(from query string\)/;
    like response('12', {method => 'GET'}), qr/<form method="POST"/;
    like response('12', {}, 'text=%CE', '%BB'), qr/U\+03BB/;
};

done_testing;
