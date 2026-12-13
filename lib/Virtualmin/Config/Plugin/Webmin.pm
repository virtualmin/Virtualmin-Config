package Virtualmin::Config::Plugin::Webmin;
use strict;
use warnings;
no warnings qw(once);
use parent 'Virtualmin::Config::Plugin';
use Fcntl qw(LOCK_EX);
use File::Temp ();

our $config_directory;
our (%gconfig, %miniserv);

my $log = Log::Log4perl->get_logger("virtualmin-config-system");

sub new {
  my ($class, %args) = @_;

  # inherit from Plugin
  my $self = $class->SUPER::new(name => 'Webmin', %args);

  return $self;
}

# Use Webmin's own checks for the services configured by this run.
sub bundle_monitors {
  my ($self, $configured) = @_;
  my %types = (
    Apache => 'apache', Bind => 'bind8', Dovecot => 'dovecot',
    Fail2ban => 'fail2ban', Fail2banFirewalld => 'fail2ban',
    Firewalld => 'firewalld', MySQL => 'mysql', Nginx => 'nginx::nginx',
    Postfix => 'postfix', PostgreSQL => 'postgresql', ProFTPd => 'proftpd',
    Usermin => 'usermin', Webmin => 'webmin',
  );
  my %monitors;
  for my $plugin (keys %$configured) {
    my $type = $types{$plugin} or next;
    my ($module) = split /::/, $type;
    next unless foreign_installed($module);
    $monitors{$module} = { id => $module, type => $type, depends => $module,
      desc => $status::text{"type_$type"} || $plugin };
    $monitors{$module}{dashboard_service} = 'virtual-server::usermin'
      if $module eq 'usermin';
  }

  # Use bootup-service checks for daemons without a native monitor.
  foreign_require('init');
  my @units;
  push @units, ['saslauthd', 'SASL authentication', 'saslauthd'] if $configured->{SASL};
  push @units, ['ntpd', 'NTP'] if $configured->{NTP};
  push @units, ['mailman', 'Mailman'], ['mailman3', 'Mailman 3']
    if $configured->{Mailman};
  if ($configured->{ClamAV}) {
    push @units, map { [$_, 'ClamAV', 'virus'] } qw(clamd@scan clamd clamav-daemon);
    push @units, ['clamav-freshclam', 'ClamAV database updates'];
  }
  # Virtualmin sets up PHP-FPM and, on full bundles, DKIM.
  if ($configured->{Virtualmin}) {
    foreign_require('virtual-server');
    push @units, ['opendkim', 'OpenDKIM']
      if $self->bundle() !~ /mini/i && $virtual_server::config{dkim_enabled};
    for my $fpm (virtual_server::list_php_fpm_configs()) {
      my $unit = $fpm->{init};
      next if !$unit || $fpm->{err};
      push @units, [$unit, "PHP-FPM $fpm->{shortversion}", "fpm:$unit"];
    }
  }
  # Only enabled services should be checked after the next reboot.
  for my $service (@units) {
    my ($unit, $desc, $feature) = @$service;
    next unless init::action_status($unit) == 2;
    # Use full systemd unit names and retain SysV script names on mixed hosts.
    my $action = init::get_action_mode($unit) eq 'systemd'
      ? init::action_unit($unit) : $unit;
    # Webmin uses the ID as both a filename and a raw query value.
    my $id = "init-$unit";
    $id =~ s/([^A-Za-z0-9_.@-])/sprintf('~%02X', ord($1))/ge;
    $monitors{$id} = { id => $id, type => 'init', depends => 'init',
      action => $action, desc => $desc };
    $monitors{$id}{dashboard_service} = "virtual-server::$feature" if $feature;
  }
  return values %monitors;
}

# Publish all checks together and preserve existing monitor selections.
sub seed_status_monitors {
  my ($self, $configured) = @_;
  my $dir = $status::services_dir;
  return if -e $dir;

  # Serialize installers even when Webmin file locking is disabled.
  my $parent = $status::module_config_directory;
  open(my $lock, '<', $parent) || die "Cannot open $parent: $!";
  flock($lock, LOCK_EX) || die "Cannot lock $parent: $!";

  return if -e $dir;

  # A sibling directory keeps the final rename on the same filesystem.
  my @monitors = $self->bundle_monitors($configured);
  my $tmp = File::Temp->newdir('services.XXXXXXXX', DIR => $parent);
  {
    local $status::services_dir = "$tmp";
    status::save_service($_) for @monitors;
  }

  # Webmin may have created its defaults under this lock in the meantime.
  lock_file($dir) || die "Cannot lock $dir: $!";
  my $err;
  if (!-e $dir && !rename($tmp, $dir)) {
    $err = "$!";
  }
  unlock_file($dir);
  die "Cannot install status monitors in $dir: $err" if defined $err;
}

# Set up scheduled monitoring after all plugins in an explicit bundle finish.
sub configure_status {
  my ($self, $configured) = @_;
  my $locked_file;
  eval {
    local $main::error_must_die = 1;
    foreign_require('status');
    $self->seed_status_monitors($configured);

    # The schedule may have changed since Webmin cached the module config.
    my $config_file = "$status::module_config_directory/config";
    lock_file($config_file) || die "Cannot lock $config_file: $!";
    $locked_file = $config_file;
    %status::config = ();
    if (-e $config_file) {
      read_file($config_file, \%status::config) || die "Cannot read $config_file: $!";
    }

    # Retain the configured schedule and default to a five-minute interval.
    $status::config{'sched_mode'} = 1;
    $status::config{'sched_int'}    ||= 5;
    $status::config{'sched_offset'} ||= 0;
    save_module_config(\%status::config, 'status');
    # Crontab may have added header lines since Webmin cached job positions.
    @cron::cron_jobs_cache = ();
    status::setup_cron_job();
  };
  my $err = $@;
  unlock_file($locked_file) if $locked_file;
  if ($err) {
    $log->error("Error configuring status monitors: $err");
    error($err);
  }
}

# Actions method performs whatever configuration is needed for this
# plugin. TODO Needs to make a backup so changes can be reverted.
sub actions {
  my $self = shift;

  $self->use_webmin();

  $self->spin();
  eval {
    # Disable Webmin upgrades from UI
    save_module_acl( { disallow => 'upgrade' }, 'root', 'webmin' );
    # Update Webmin configuration
    foreign_require("webmin");
    $gconfig{'nowebminup'}   = 1;
    $gconfig{'theme'}        = "authentic-theme";
    $gconfig{'mobile_theme'} = "authentic-theme";
    $gconfig{'logfiles'}     = 1;
    # Update Webmin tempdir if the filesystem is tmpfs
    if (!$gconfig{'tempdir'} && defined &default_webmin_temp_dir) {
      foreign_require("mount");
      my $tmp = &default_webmin_temp_dir();
      my (undef, undef, $disks, undef) = &mount::local_disk_space();
      foreach my $disk (@$disks) {
        if (&is_under_directory($disk->{'dir'}, $tmp)) {
          if ($disk->{'type'} eq 'tmpfs' && -d '/var/tmp') {
            $gconfig{'tempdir'} = '/var/tmp/.webmin';
            $gconfig{'tempdirdelete'} = 1;
            last;
          }
        }
      }
    }
    lock_file("$config_directory/config");
    write_file("$config_directory/config", \%gconfig);
    unlock_file("$config_directory/config");
    # Configure miniserv
    get_miniserv_config(\%miniserv);
    $miniserv{'preroot'}            = "authentic-theme";
    $miniserv{'ssl'}                = 1;
    $miniserv{'ssl_cipher_list'}    = $webmin::strong_ssl_ciphers;
    $miniserv{'twofactor_provider'} = 'totp';
    put_miniserv_config(\%miniserv);
    {
      # Module install checks can reload libraries imported by earlier plugins.
      my $webmin_root = $self->root();
      my $warning_handler = $SIG{__WARN__};
      local $SIG{__WARN__} = sub {
        my $warning = join('', @_);
        return if $warning =~
          m{\ASubroutine \S+ redefined at \Q$webmin_root\E/[^/]+/[^/]+-lib\.pl line \d+\.\n?\z};

        local $SIG{__WARN__} = $warning_handler;
        warn @_;
      };
      webmin::build_installed_modules(1);
    }
    # Restart Webmin to apply changes
    webmin::restart_miniserv();
    # Mailboxes configuration
    my $mini_stack =
      (defined $self->bundle() && $self->bundle() =~ /mini/i) ?
        ($self->bundle() =~ /LEMP/i ? 'LEMP' : 'LAMP') : 0;
    # Configure the Read User Mail module to look for sub-folders
    # under ~/Maildir
    if (!$mini_stack) {
      my %mconfig = foreign_config("mailboxes");
      $mconfig{'mail_usermin'}    = "Maildir";
      $mconfig{'from_virtualmin'} = 1;
      $mconfig{'spam_buttons'} = 'list,mail';
      save_module_config(\%mconfig, "mailboxes");
    }
    # Disable auto updates and make Webmin install security updates
    foreign_require("init");
    foreign_require("package-updates");
    foreach (@package_updates::auto_update_services) {
      &init::deactivate_action($_, 0) if defined &init::deactivate_action;
    }
    $self->done(1);    # OK!
  };
  if ($@) {
    $log->error("Error configuring Webmin: $@");
    $self->done(0);    # NOK!
  }
}

1;
