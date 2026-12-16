use strict;
use warnings;
use Future::AsyncAwait;

async sub app {
    my ($scope, $receive, $send) = @_;

    die "Unsupported scope type: $scope->{type}" if $scope->{type} ne 'http';

    my $supports_fullflush = exists $scope->{extensions}{fullflush};

    await $send->({
        type    => 'http.response.start',
        status  => 200,
        headers => [ [ 'content-type', 'text/plain' ] ],
    });

    my $lines = 3;
    for my $n (1 .. $lines) {
        my $more = $n < $lines ? 1 : 0;
        await $send->({
            type => 'http.response.body',
            body => "Line $n\n",
            more => $more,
        });

        await $send->({ type => 'http.fullflush' }) if $more && $supports_fullflush;
    }
}

\&app;
