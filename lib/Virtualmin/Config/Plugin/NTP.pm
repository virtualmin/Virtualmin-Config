package Virtualmin::Config::Plugin::NTP;
use strict;
use warnings;
no warnings qw(once);
use 5.010;
use parent qw(Virtualmin::Config::Plugin);
use Time::HiRes qw( sleep );
my $log = Log::Log4perl->get_logger("virtualmin-config-system");

sub new {
  my ($class, %args) = @_;

  # inherit from Plugin
  my $self = $class->SUPER::new(name => 'NTP', %args);

  return $self;
}

# Adjust the clock and enable the NTP daemon when this host uses it.
sub actions {
  my $self = shift;
  my $clocksource = "";

  $self->spin();
  sleep 0.5;
  eval {
    local $main::error_must_die = 1;
    my $clockfile
      = "/sys/devices/system/clocksource/clocksource0/current_clocksource";
    if (-e $clockfile) {
      open(my $CLOCK, "<", $clockfile) or die "Couldn't open $clockfile: $!";
      $clocksource = <$CLOCK> // "";
      close $CLOCK;
      chomp($clocksource);
    }
    if ($clocksource eq "kvm-clock") {
      $log->info("System clock source is kvm-clock, skipping NTP");
      return $self->done(2);
    }

    if ($clocksource eq "" || $clocksource eq "jiffies") {
      $log->info("Could not determine system clock source, skipping NTP");
      return $self->done(2);
    }

    # Prefer the Debian wrapper when installed so it uses the system settings.
    my ($ntpdate) = grep { -x $_ } qw(/usr/sbin/ntpdate-debian /usr/sbin/ntpdate);
    return $self->done(2) unless $ntpdate;
    my $sync_failed = $self->logsystem($ntpdate);
    $log->warn("Initial clock sync with $ntpdate failed") if $sync_failed;

    # Load the service API even when NTP runs as a standalone plugin.
    $self->use_webmin();
    foreign_require('init');
    # Verify the service was enabled because the init API returns no result.
    my $status = init::action_status('ntpd');
    if ($status == 1) {
      init::enable_at_boot('ntpd');
      init::action_status('ntpd') == 2 or die "Could not enable ntpd at boot\n";
    }
    $self->done($sync_failed && !$status ? 2 : 1);
  };

  if ($@) {
    $log->error("Error configuring NTP: $@");
    $self->done(0);
  }
}

1;
