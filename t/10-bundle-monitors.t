use strict;
use warnings;
no warnings qw(once redefine);
use Test::More;
use File::Temp qw(tempdir);
use Module::Load;
use Virtualmin::Config::Plugin::Webmin;

my $tmp = tempdir(CLEANUP => 1);
my %result;
# Exercise real bundle selection, dependency resolution, and plugin results
# without reconfiguring the host. Every native service is available here.
for my $name (Virtualmin::Config->new()->list_plugins()) {
  my $class = "Virtualmin::Config::Plugin::$name";
  load $class;
  next if $name eq 'Mailman';
  no strict 'refs';
  *{"${class}::actions"} = sub { $_[0]->done($result{$name} // 1) };
}
local *Virtualmin::Config::Plugin::spinner = sub {};
local *Virtualmin::Config::Plugin::Webmin::foreign_installed = sub { 1 };
local *Virtualmin::Config::Plugin::Webmin::foreign_require = sub {};
local *init::action_status = sub { 0 };
local *virtual_server::list_php_fpm_configs = sub { () };

# Run the selected plugins and return their proposed monitors.
sub configure {
  my $monitors;
  local *Virtualmin::Config::Plugin::Webmin::configure_status = sub {
    my ($plugin, $configured) = @_;
    $monitors = { map { $_->{id} => $_ } $plugin->bundle_monitors($configured) };
  };
  Virtualmin::Config->new(log => "$tmp/config.log", @_)->run();
  return $monitors;
}

for my $stack (qw(LAMP LEMP)) {
  my $server = $stack eq 'LAMP' ? 'apache' : 'nginx';
  my $other = $stack eq 'LAMP' ? 'nginx' : 'apache';
  my $mini = configure(bundle => "Mini$stack");
  ok($mini->{$server} && !$mini->{$other}, "Mini$stack chooses its web server");
  is($mini->{$server}{depends}, $server, "$server requires its Webmin module");
  ok(!$mini->{bind8} && !$mini->{postgresql}, "Mini$stack omits unselected DNS and PostgreSQL");
  my $full = configure(bundle => $stack);
  ok($full->{bind8} && $full->{postfix} && $full->{dovecot}, "$stack includes DNS and mail");
}

my $extra = configure(bundle => 'MiniLAMP', include => ['postgresql', 'Bind'], exclude => ['mysql']);
is($extra->{postgresql}{type}, 'postgresql', 'additional PostgreSQL uses its native Webmin check');
ok($extra->{bind8} && !$extra->{mysql}, 'explicit includes and excludes reach the monitors');
%result = (PostgreSQL => 0, Bind => 2);
my $partial = configure(bundle => 'LAMP', include => ['PostgreSQL']);
ok($partial->{apache} && !$partial->{bind8} && !$partial->{postgresql}, 'failed and skipped plugins add no monitors');
ok(!defined configure(include => ['webmin']), 'Webmin alone leaves monitors and scheduling alone');

{
  local *Virtualmin::Config::Plugin::spin = sub {};
  local *Virtualmin::Config::Plugin::use_webmin = sub {};
  local *Virtualmin::Config::Plugin::Mailman::foreign_require = sub {};
  local *Virtualmin::Config::Plugin::Mailman::foreign_check = sub { $_[0] eq 'virtualmin-mailman' };
  local *virtualmin_mailman::get_mailman_version = sub { 2.1 };
  local $virtualmin_mailman::config{'append_prefix'} = 1;
  local *Virtualmin::Config::Plugin::Mailman::get_system_hostname = sub { 'example.com' };
  local *init::get_action_mode = sub { 'init' };
  local *init::action_status = sub { $_[0] eq 'mailman' ? 2 : 0 };
  for my $scenario (qw(existing created failed no_random)) {
    local *virtualmin_mailman::needs_mailman_list = sub { $scenario ne 'existing' };
    local *acl::generate_random_id = sub { $scenario eq 'no_random' ? undef : 'test-password' };
    local *virtualmin_mailman::create_list = sub {
      die 'The existing list should be reused' if $scenario eq 'existing';
      fail('List creation requires a password') if $scenario eq 'no_random';
      ok(!$virtualmin_mailman::config{'append_prefix'}, 'the site list uses its unsuffixed name')
        if $scenario eq 'created';
      ok($_[5] eq 'test-password', 'the new list receives the generated password') if $scenario eq 'created';
      return $scenario eq 'failed' ? 'Cannot create list' : undef;
    };
    my $checks = configure(bundle => 'MiniLAMP', include => ['Mailman']);
    is(exists $checks->{'init-mailman'}, $scenario eq 'existing' || $scenario eq 'created',
      "Mailman monitor follows configuration result when the list is $scenario");
  }
  # Mailman 3 gives root its version only through the --version option.
  local *virtualmin_mailman::get_mailman_version = sub { undef };
  local $virtualmin_mailman::mailman_cmd = "/usr/lib/mailman3/bin/mailman";
  local *virtualmin_mailman::needs_mailman_list = sub { die 'Mailman 3 needs no default list' };
  local *init::action_status = sub { $_[0] eq 'mailman3' ? 2 : 0 };
  my $version = "GNU Mailman 3.3.10 (Tom Sawyer)\n";
  for my $case ([0, $version, 'init', 'Mailman 3 gets a bootup check'],
                [1 << 8, $version, undef, 'a failed version command adds no monitor'],
                [0, '', undef, 'the Virtualmin module alone does not configure Mailman']) {
    my ($status, $reply, $type, $label) = @$case;
    local *Virtualmin::Config::Plugin::Mailman::backquote_command = sub {
      $? = $status;
      return $_[0] =~ / --version / ? $reply : "";
    };
    my $checks = configure(bundle => 'MiniLAMP', include => ['Mailman']);
    is($checks->{'init-mailman3'}{type}, $type, $label);
  }
}

{
  local $init::init_mode = 'systemd';
  my %enabled = map { $_ => 1 } qw(php8.4-fpm clamd@scan postgrey saslauthd);
  local *init::action_status = sub { $enabled{$_[0]} ? 2 : 1 };
  local *init::get_action_mode = sub { $_[0] eq 'saslauthd' ? 'init' : 'systemd' };
  local *init::action_unit = sub { "$_[0].service" };
  local *virtual_server::list_php_fpm_configs = sub {
    return map { { init => "php$_-fpm", shortversion => $_ } } qw(8.3 8.4);
  };
  my $full = configure(bundle => 'LAMP');
  my @fpm = grep { /^init-php/ } keys %$full;
  is_deeply([map { $full->{$_}{action} } @fpm], ['php8.4-fpm.service'],
    'only enabled PHP-FPM instances get a check using the full systemd unit name');
  is($full->{'init-clamd@scan'}{type}, 'init', 'ClamAV instance keeps its ID in the edit link');
  ok(!$full->{'init-postgrey'}, 'an enabled Postgrey service alone gets no monitor');
  my $sasl = $full->{'init-saslauthd'};
  is($sasl->{depends}, 'init', 'bootup service checks require the init module');
  is($sasl->{action}, 'saslauthd', 'a SysV script on a systemd host keeps its script name');
}

{
  local $status::module_config_directory = $tmp;
  local $status::services_dir = "$tmp/services";
  mkdir("$tmp/services.new") or die $!;
  my $locked;
  local *Virtualmin::Config::Plugin::Webmin::lock_file = sub { $locked = shift };
  local *Virtualmin::Config::Plugin::Webmin::unlock_file = sub { undef $locked };
  my $plugin = Virtualmin::Config::Plugin::Webmin->new(bundle => 'MiniLAMP');
  my $fail = 1;
  local *status::save_service = sub {
    open(my $fh, '>', "$status::services_dir/$_[0]->{id}.serv") or die $!;
    close($fh) or die $!;
    die "Interrupted save\n" if $fail;
  };
  eval { $plugin->seed_status_monitors({ Apache => 1 }) };
  like($@, qr/Interrupted save/, 'a failed monitor save is reported');
  ok(!-e "$tmp/services", 'an incomplete set of monitors stays hidden');
  ok(-d "$tmp/services.new" && !-e "$tmp/services.new/apache.serv",
    'an interrupted save leaves an unrelated directory untouched');
  $fail = 0;
  $plugin->seed_status_monitors({ Apache => 1 });
  $plugin->seed_status_monitors({ Nginx => 1 });
  ok(-f "$tmp/services/apache.serv" && !-e "$tmp/services/nginx.serv",
    'a retry installs monitors and later runs preserve them');
  ok(-d "$tmp/services.new", 'an unrelated directory survives setup and retries');

  # Debian's crontab adds three header lines after the first job is saved.
  local @cron::cron_jobs_cache = ({ command => "$tmp/monitor.pl", line => 0 });
  my %saved;
  local *Virtualmin::Config::Plugin::Webmin::error = sub { die @_ };
  local *Virtualmin::Config::Plugin::Webmin::save_module_config = sub { %saved = %{$_[0]} };
  local *status::setup_cron_job = sub {
    is(scalar @cron::cron_jobs_cache, 0, 'cron must reload job positions before replacing the monitor');
    is_deeply(\%status::config, \%saved, 'cron uses the saved settings');
  };
  open(my $fh, '>', "$tmp/config") or die $!;
  close($fh) or die $!;
  {
    local *Virtualmin::Config::Plugin::Webmin::read_file = sub { 0 };
    eval { $plugin->configure_status({}) };
    like($@, qr/Cannot read/, 'an unreadable schedule stops setup');
    ok(!$locked && !%saved, 'a failed read releases the lock without saving defaults');
  }
  # Another writer changed the interval and removed the old email address.
  local %status::config = (sched_int => 5, sched_email => 'old@example.com');
  local *Virtualmin::Config::Plugin::Webmin::read_file = sub {
    is($locked, $_[0], 'the schedule is read under its lock');
    @{$_[1]}{qw(sched_int sched_offset sysinfo)} = (23, 2, 1);
    return 1;
  };
  $plugin->configure_status({});
  is_deeply(\%saved, { sched_mode => 1, sched_int => 23, sched_offset => 2, sysinfo => 1 },
    'enabling checks preserves edits made after the module loaded');
  ok(!$locked, 'the schedule lock is released');
}

done_testing();
