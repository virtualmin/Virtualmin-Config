package Virtualmin::Config::Plugin::Mailman;
use strict;
use warnings;
no warnings qw(once);
use parent 'Virtualmin::Config::Plugin';

our $config_directory;
our (%gconfig, %miniserv);

my $log = Log::Log4perl->get_logger("virtualmin-config-system");

sub new {
  my ($class, %args) = @_;

  # inherit from Plugin
  my $self = $class->SUPER::new(name => 'Mailman', %args);

  return $self;
}

# Create the default list if this Mailman version needs one.
sub actions {
  my $self = shift;

  $self->use_webmin();
  $self->spin();

  return $self->done(2) unless foreign_check('virtualmin-mailman');
  eval {
    local $main::error_must_die = 1;
    foreign_require('virtualmin-mailman');
    unless (virtualmin_mailman::get_mailman_version()) {
      # Mailman 3 allows --version as root and needs no default list.
      my $cmd = quotemeta($virtualmin_mailman::mailman_cmd);
      my $out = backquote_command("$cmd --version 2>/dev/null </dev/null");
      return $self->done(1) if !$? && $out && $out =~ /\bGNU\s+Mailman\s+3\.\d/i;
      $log->info("Could not determine the Mailman version, skipping");
      return $self->done(2);
    }

    if (virtualmin_mailman::needs_mailman_list()) {
      foreign_require('acl');
      my $password = acl::generate_random_id() or die "Cannot generate the Mailman list password\n";
      # The site list has no domain suffix.
      local $virtualmin_mailman::config{'append_prefix'} = 0;
      my $err = virtualmin_mailman::create_list(
        "mailman", undef, "Default mailing list", undef,
        "root\@" . get_system_hostname(), $password
      );
      die "$err\n" if $err;
    }
    $self->done(1);
  };
  if ($@) {
    $log->error("Error configuring Mailman: $@");
    $self->done(0);
  }
}

1;
