#!/usr/bin/env perl

use strict;
use warnings;

use Future::AsyncAwait;
use File::Basename;
use File::Spec;

use JobRunner::Worker qw(start_worker stop_worker);
use JobRunner::HTTP;
use JobRunner::SSE;
use JobRunner::WebSocket;

JobRunner::HTTP::set_public_dir(File::Spec->catdir(dirname(__FILE__), 'public'));

my %handlers = (
    http      => JobRunner::HTTP::handler(),
    sse       => JobRunner::SSE::handler(),
    websocket => JobRunner::WebSocket::handler(),
    lifespan  => \&_handle_lifespan,
);

my $app = async sub {
    my ($scope, $receive, $send) = @_;
    my $handle = $handlers{$scope->{type}} or die "Unsupported scope type: $scope->{type}";
    await $handle->($scope, $receive, $send);
};

async sub _handle_lifespan {
    my ($scope, $receive, $send) = @_;

    while (1) {
        my $event = await $receive->();
        if ($event->{type} eq 'lifespan.startup') {
            my $ok = eval { start_worker(3); 1 };
            return await $send->({ type => 'lifespan.startup.failed', message => "$@" }) unless $ok;
            warn "[lifespan] Job Runner started (worker concurrency: 3)\n";
            await $send->({ type => 'lifespan.startup.complete' });
        }
        elsif ($event->{type} eq 'lifespan.shutdown') {
            my $ok = eval { await stop_worker(); 1 };
            return await $send->({ type => 'lifespan.shutdown.failed', message => "$@" }) unless $ok;
            warn "[lifespan] Job Runner stopped\n";
            return await $send->({ type => 'lifespan.shutdown.complete' });
        }
    }
}

$app;
