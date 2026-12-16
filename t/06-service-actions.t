use strict;
use warnings;
no warnings qw(once redefine);
use Test::More;

require_ok('Virtualmin::Config::Plugin');

my $plugin = Virtualmin::Config::Plugin->new(name => 'Test');

{
  local *init::start_action = sub { return (1, 'started'); };
  local *init::status_action = sub { return 1; };
  ok($plugin->run_service_action('start', 'example'),
    'successful service action returns true');
}

{
  local *init::restart_action = sub { return (0, " address in use\n"); };
  eval { $plugin->run_service_action('restart', 'example'); };
  like($@, qr/^Failed to restart example: address in use/,
    'failed service action includes the command output');
}

{
  local *init::start_action = sub { return (1, ''); };
  local *init::status_action = sub { return 0; };
  eval { $plugin->run_service_action('start', 'example'); };
  like($@, qr/^Failed to start example: example is not running/,
    'successful command with a stopped service reports failure');
}

{
  local *init::stop_action = sub { return (1, ''); };
  local *init::status_action = sub { return 1; };
  eval { $plugin->run_service_action('stop', 'example'); };
  like($@, qr/^Failed to stop example: example is still running/,
    'successful command with a running service reports failure');
}

eval { $plugin->run_service_action('invalid', 'example'); };
like($@, qr/^Unsupported service action 'invalid'/,
  'unsupported service action fails explicitly');

{
  require_ok('Virtualmin::Config::Plugin::Virtualmin');
  my $setup = Virtualmin::Config::Plugin::Virtualmin->new();
  local *Virtualmin::Config::Plugin::Virtualmin::foreign_require = sub {};
  local $init::init_mode = 'systemd';
  my $acme = 1;
  my (%acl, @writes);
  local $Virtualmin::Config::Plugin::Virtualmin::config_directory = '/etc/webmin';
  local *Virtualmin::Config::Plugin::Virtualmin::foreign_check = sub { $acme && $_[0] eq 'acme' };
  local *Virtualmin::Config::Plugin::Virtualmin::lock_file = sub { 1 };
  local *Virtualmin::Config::Plugin::Virtualmin::unlock_file = sub {};
  local *Virtualmin::Config::Plugin::Virtualmin::get_module_acl = sub { %acl };
  local *Virtualmin::Config::Plugin::Virtualmin::save_module_acl = sub {
    my ($settings, @target) = @_;
    %acl = %$settings;
    push @writes, [@target];
  };
  local *init::is_systemd_service = sub { 0 };
  my (%boot, %active, @changes);
  local *init::action_status = sub { $boot{$_[0]} // 0 };
  local *init::status_action = sub { $active{$_[0]} };
  local *init::disable_at_boot = sub {
    push @changes, "disable $_[0]";
    $boot{$_[0]} = 1;
  };
  local *init::stop_action = sub {
    push @changes, "stop $_[0]";
    $active{$_[0]} = 0;
    return (1, '');
  };

  for my $timer (qw(certbot.timer certbot-renew.timer)) {
    %boot = ($timer => 2);
    %active = ($timer => 1);
    @changes = ();
    $setup->disable_certbot_timers();
    $setup->disable_certbot_timers();
    is_deeply(\@changes, ["disable $timer", "stop $timer"],
      "setup disables and stops only the installed $timer once");
  }

  is_deeply(\%acl, { edit_timer => 0 }, 'hide timer controls on a fresh install');
  is_deeply(\@writes, [['root', 'acme', 1]], 'update only root once without changing group permissions');

  %acl = (edit_timer => 1, edit_keys => 0);
  my %files = (
    managed => "[renewalparams]\nautorenew = False\n",
    external => "[renewalparams]\nautorenew = True\n",
    default => "[renewalparams]\nauthenticator = webroot\n",
    other_section => "[renewalparams]\n[[webroot_map]]\nautorenew = False\n",
  );
  local *Virtualmin::Config::Plugin::Virtualmin::read_file_contents = sub { $files{$_[0]} };
  %boot = ('certbot.timer' => 2);
  %active = ('certbot.timer' => 1);
  @changes = ();
  for my $file (qw(external default other_section unreadable)) {
    $setup->disable_certbot_timers('managed', $file);
    is_deeply(\@changes, [], "keep the timer for a $file renewal file");
  }

  is($acl{edit_timer}, 1, 'keep timer controls when an existing certificate may need Certbot');

  %boot = ('certbot.timer' => 1, 'certbot-renew.timer' => 2);
  %active = ('certbot.timer' => 1, 'certbot-renew.timer' => 0);
  @changes = ();
  $setup->disable_certbot_timers('managed');
  is_deeply(\@changes, ['disable certbot-renew.timer', 'stop certbot.timer'],
    'only opted-out certificates remain, so disable boot and stop running timers');
  is_deeply(\%acl, { edit_timer => 0, edit_keys => 0 }, 'preserve other ACME permissions');

  %acl = ();
  $acme = 0;
  $setup->disable_certbot_timers();
  is_deeply(\%acl, {}, 'skip the ACL on Webmin versions without the ACME module');
  $acme = 1;
  $init::init_mode = 'rc';
  $setup->disable_certbot_timers();
  is_deeply(\%acl, {}, 'skip the ACL on systems without systemd');
}

done_testing();
