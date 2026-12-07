#!/usr/bin/env bash
# Apply the Codex preflight in the destination shell, then exec the launch.
# Usage: bash fm-codex-tier-launch.sh <opt-in-file> <state-dir> <codex-bin> [args...]
# The config/codex-service-tier section in docs/configuration.md owns the policy.

script_dir=${BASH_SOURCE[0]%/*}
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$script_dir/fm-config-inherit-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$script_dir/fm-timeout-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$script_dir/fm-quota-axi-lib.sh"

fm_codex_tier_config() {
  perl -MTime::Piece -MFcntl=O_RDONLY,O_NONBLOCK,O_NOFOLLOW -e '
    sysopen(my $file, $ARGV[0], O_RDONLY | O_NONBLOCK | O_NOFOLLOW) or exit 0;
    -f $file or exit 0;
    my $size = read($file, my $config, 256);
    defined $size && $size < 256 && eof($file) or exit 0;
    if ($config =~ /\Afast\nuntil ([0-9]{4}-[0-9]{2}-[0-9]{2})(?:\ncredit-cap [0-9]+(?:\.[0-9]+)?)?\n?\z/) {
      my $until = $1;
      my $date = eval { Time::Piece->strptime($until, "%Y-%m-%d")->ymd };
      print $config if defined $date && $date eq $until;
    }
  ' -- "$1"
}

codex_login() {
  fm_run_timed 5 perl -MCwd=getcwd -MIPC::Open2 -MJSON::PP -MIO::Handle -e '
    for my $key (qw(OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN OPENAI_BASE_URL)) {
      exit 1 if ($ENV{$key} // "") ne "";
    }
    my $pid = open2(my $output, my $input, $ARGV[0], "app-server", "--listen", "stdio://");
    $input->autoflush(1);
    sub call {
      my ($id, $method, $params) = @_;
      my $request = {id => $id, method => $method};
      $request->{params} = $params if defined $params;
      print $input encode_json($request), "\n";
      while (my $line = <$output>) {
        my $response = decode_json($line);
        return $response->{result} if defined $response->{id} && $response->{id} eq $id;
      }
      die "Codex closed the connection";
    }
    sub first_party_chatgpt {
      my ($config) = @_;
      return 0 unless ref($config) eq "HASH";
      return 0 if ($config->{model_provider} // "openai") ne "openai";
      return 0 if ($config->{openai_base_url} // "") ne "";
      return 0 if grep { $config->{features}{$_} } qw(runtime_agent_instances use_agent_identity);
      return 0 if ($config->{chatgpt_base_url} // "https://chatgpt.com/backend-api/")
        !~ m{\Ahttps://chatgpt\.com/backend-api/?\z};
      my $provider = $config->{model_providers}{openai} // {};
      return 0 unless ref($provider) eq "HASH";
      return !grep { defined $provider->{$_} }
        qw(base_url env_key experimental_bearer_token auth gateway_oauth http_headers env_http_headers);
    }

    my $login = eval {
      call(1, "initialize", {
        clientInfo => {name => "firstmate", version => "1"},
        capabilities => {experimentalApi => JSON::PP::true},
      }) or die "Codex initialization failed";
      print $input "{\"method\":\"initialized\"}\n";
      my $cwd = getcwd() // die "Unresolved workspace directory";
      my $config = call(2, "config/read", {cwd => $cwd});
      my $managed = call(3, "configRequirements/read");
      ref($managed) eq "HASH" && exists $managed->{requirements}
        or die "Unverified managed requirements";
      my $requirements = $managed->{requirements} // {};
      ref($requirements) eq "HASH" or die "Unverified managed requirements";
      first_party_chatgpt($config->{config}) && first_party_chatgpt({
        model_provider => $requirements->{modelProvider},
        model_providers => $requirements->{modelProviders},
        chatgpt_base_url => $requirements->{chatgptBaseUrl},
        features => $requirements->{featureRequirements},
      }) or die "Unverified inference configuration";
      my $account = call(4, "account/read", {refreshToken => JSON::PP::false});
      ($account->{workspaceRouting}{backendOrigin} // "") eq "https://chatgpt.com"
        or die "Unverified inference endpoint";
      my $workspace = $account->{workspaceRouting}{chatgptAccountId};
      my $email = $account->{account}{email};
      $account->{account}{type} eq "chatgpt" && defined $workspace && defined $email
        ? "$workspace $email" : undef;
    };
    kill "TERM", $pid;
    waitpid $pid, 0;
    defined $login or exit 1;
    print "$login\n";
  ' "$1"
}

codex_tier_quota_reason() {
  local state=$1 binary=$2 cap=$3 stop_path=$4
  local codex_home raw row login destination_login remaining spend_window runway outcome=invalid
  codex_home=${CODEX_HOME:-${HOME:+$HOME/.codex}}
  if [[ "$codex_home" != /* ]]; then
    printf 'Codex quota unknown: destination Codex home is unresolved\n'
    return
  fi
  if ! raw=$(CODEX_HOME="$codex_home" fm_run_timed 20 \
      quota-axi --provider codex --profile-only --full --json --no-credential-refresh </dev/null); then
    printf 'Codex quota unknown: native quota-axi probe failed or timed out (Fast requires quota-axi 0.1.44 or later with --profile-only)\n'
    return
  fi
  if ! printf '%s\n' "$raw" | fm_quota_json_valid; then
    printf 'Codex quota unknown: quota-axi returned an unreadable report\n'
    return
  fi
  row=$(jq -ce '.providers[] | select(.provider == "codex")' <<< "$raw") || {
    printf 'Codex quota unknown: no Codex report\n'
    return
  }
  if jq -e '.state.status == "rate_limited"' <<< "$row" >/dev/null; then
    printf 'Codex is rate-limited\n'
    return
  fi
  if ! login=$(jq -er '
    select(.source == "oauth" and .state.status == "fresh" and .state.stale == false and .state.reused != true) |
    .account |
    (.accountId | strings | select(test("^[A-Za-z0-9_-]+$"))) as $workspace |
    (.email | strings | select(test("^[^[:space:][:cntrl:]]+@[^[:space:][:cntrl:]]+$"))) as $email |
    "\($workspace) \($email)"
  ' <<< "$row"); then
    printf 'Codex quota unknown: native reading could not be matched to the destination login\n'
    return
  fi
  if ! destination_login=$(codex_login "$binary"); then
    printf 'Codex quota unknown: inference credential could not be verified for the destination login\n'
    return
  fi
  if [ "$destination_login" != "$login" ]; then
    printf 'Codex quota unknown: native reading could not be matched to the destination login\n'
    return
  fi
  if ! remaining=$(jq -er '
    .credits | select(. == null or type == "object") |
    select(.unlimited == null or .unlimited == false) |
    .remaining | if . == null then "" else numbers | select(isfinite and . >= 0) end
  ' <<< "$row"); then
    printf 'Codex credit balance unknown, so the cap cannot be checked\n'
    return
  fi
  if ! spend_window=$(jq -r '
    .windows | arrays |
    any(.[]; .id == "spend_control" and (.usedCredits != null or .remainingCredits != null))
  ' <<< "$row") || [ -z "$spend_window" ]; then
    printf 'Codex credit spend is unknown, so the cap cannot be checked\n'
    return
  fi
  if [ -n "$remaining" ]; then
    outcome=$(perl -MMath::BigFloat -MFcntl=O_RDONLY,O_NONBLOCK,O_NOFOLLOW -e '
      my ($login, $remaining, $cap) = map { chomp; $_ } <STDIN>;
      sysopen(my $baseline, $ARGV[0], O_RDONLY | O_NONBLOCK | O_NOFOLLOW) or exit 1;
      my (undef, undef, $mode, undef, $owner) = stat($baseline);
      defined $mode && -f _ && $owner == $> && !($mode & 0077) or exit 1;
      local $/;
      my $record = <$baseline> // "";
      $record =~ /\A\Q$login\E ([0-9]+(?:\.[0-9]+)?)\n?\z/ or exit 1;
      my $drawn = Math::BigFloat->new($1)->bsub($remaining);
      print $drawn->is_neg ? "above" : length($cap) && $drawn->bcmp($cap) >= 0 ? "capped" : "ok";
    ' -- "$state/codex-credit-baseline" <<EOF
$login
$remaining
$cap
EOF
) || outcome=invalid
    case "$outcome" in
      above|capped)
        if ! mkdir -m 700 -- "$stop_path" && [ ! -d "$stop_path" ]; then
          printf 'Codex credit rollout stop could not be recorded\n'
        elif [ "$outcome" = above ]; then
          printf 'Codex credit balance exceeds the baseline\n'
        else
          printf 'Codex credit cap reached\n'
        fi
        return
        ;;
    esac
  fi
  if [ -n "$cap" ]; then
    if [ -z "$remaining" ]; then
      printf 'Codex credit balance unknown, so the cap cannot be checked\n'
      return
    fi
    if [ "$outcome" != ok ]; then
      printf 'Codex credit baseline missing, invalid, or not private for the destination login\n'
      return
    fi
  elif [ -n "$remaining" ] || [ "$spend_window" = true ]; then
    printf 'Codex credit spend reported without a configured credit cap\n'
    return
  fi
  runway=$(jq -er '
    [.quotaSemantics.effectiveAvailability[] | select(.scope == "all_models")] |
    select(length == 1) | .[0] | select(.status == "known") |
    .runway.status | select(. != "unknown")
  ' <<< "$row") || {
    printf 'Codex quota unknown: account-wide availability is unresolved\n'
    return
  }
  if [ "$runway" = exhausted_now ] &&
     ! jq -e '.credits.remaining | numbers | . > 0' <<< "$row" >/dev/null; then
    printf 'Codex plan allowance is exhausted with no verified credits to continue\n'
  fi
}

codex_expiry_reason() {
  local until=$1 today
  if ! today=$(date +%Y-%m-%d) || ! [[ "$today" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    printf 'local date is unknown\n'
  elif [[ "$today" > "$until" ]]; then
    printf 'the opt-in expired after %s\n' "$until"
  fi
}

codex_tier_reason() {
  local file=$1 state=$2 binary=$3 config until cap reason current_config
  local stop_path="$2/codex-credit-rollout-stopped"
  if ! config=$(fm_codex_tier_config "$file") || [ -z "$config" ]; then
    printf 'config/codex-service-tier is malformed or unreadable\n'
    return
  fi
  {
    read -r
    read -r _ until
    read -r _ cap
  } <<< "$config"
  if [[ "$until" > 2026-12-31 ]]; then
    until=2026-12-31
  fi
  if [ "$(fm_config_source_present "$stop_path")" != 0 ]; then
    printf 'Codex credit rollout was stopped earlier or its status is unavailable\n'
    return
  fi
  reason=$(codex_expiry_reason "$until")
  if [ -z "$reason" ]; then
    reason=$(codex_tier_quota_reason "$state" "$binary" "$cap" "$stop_path") || return 1
  fi
  if [ -n "$reason" ]; then
    printf '%s\n' "$reason"
  elif [ "$(fm_config_source_present "$stop_path")" != 0 ]; then
    printf 'Codex credit rollout was stopped earlier or its status is unavailable\n'
  elif ! current_config=$(fm_codex_tier_config "$file") || [ "$current_config" != "$config" ]; then
    printf 'config/codex-service-tier changed or was removed during preflight\n'
  else
    codex_expiry_reason "$until"
  fi
}

file=$1 state=$2 binary=$3
shift 3
reason=$(codex_tier_reason "$file" "$state" "$binary" 2>/dev/null) || reason='Codex preflight failed'
if [ -n "$reason" ]; then
  printf 'notice: codex fast mode skipped (%s); launching in standard mode\n' "$reason" >&2
  exec "$binary" --disable fast_mode -c 'service_tier="default"' "$@"
fi
exec "$binary" --enable fast_mode -c 'service_tier="fast"' "$@"
