package ExampleConnection;

use v5.24;
use warnings;
use Future;

# These example tests simulate abnormal ends only.
sub new { bless { hooks => {} }, shift }
sub is_connected { !$_[0]{gone} }
sub disconnect_reason { $_[0]{gone} }
sub disconnect_detail { $_[0]{detail} }
sub close_code { 1000 }
sub abort { $_[0]{detail} = $_[1]; $_[0]->end('app_abort') }

sub end {
    my ($self, $reason) = @_;
    return if $self->{gone};
    $self->{gone} = $reason || 'client_closed';
    for my $id (sort { $a <=> $b } keys %{$self->{hooks}}) {
        my $cb = delete $self->{hooks}{$id} or next;
        $cb->($self->{gone}, $self->{detail});
    }
}

sub on_disconnect { shift->on_end(@_) }
sub on_end {
    my ($self, $cb) = @_;
    my $id = ++$self->{serial};
    if ($self->{gone}) { $cb->($self->{gone}, $self->{detail}) }
    else { $self->{hooks}{$id} = $cb }
    return bless [$self->{hooks}, $id], 'ExampleConnection::Registration';
}
sub ExampleConnection::Registration::remove { delete $_[0][0]{$_[0][1]} }

# Each call gets its own observer. Cancelling it releases only that wait.
sub end_future {
    my ($self) = @_;
    my $end = Future->new;
    my $registration = $self->on_end(sub { $end->done($_[0]) });
    $end->on_ready(sub { $registration->remove });
    return $end;
}

1;
