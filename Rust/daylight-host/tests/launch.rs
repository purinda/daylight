use std::net::{Ipv4Addr, SocketAddr};

use daylight_host::{
    Host, HostError, PeerId, Permissions, Status,
    launch::{LaunchConfig, LaunchError},
};

const OWNER: PeerId = PeerId([1; 32]);
const OTHER: PeerId = PeerId([2; 32]);
const KEY: &str = "0123456789abcdeFFEDCBA9876543210";
const NEW_KEY: &str = "FFEEDDCCBBAA99887766554433221100";
const MODE: &str = "2560x1440x60";

fn config(key: &str) -> LaunchConfig {
    LaunchConfig::parse("1", MODE, key, "-1").unwrap()
}

fn endpoint() -> SocketAddr {
    (Ipv4Addr::LOCALHOST, 48111).into()
}

#[test]
fn parses_client_mode_hex_and_both_key_id_encodings() {
    let launch = config(KEY);
    assert_eq!(
        (launch.width(), launch.height(), launch.fps()),
        (2560, 1440, 60)
    );
    assert_eq!(
        launch.input_key(),
        &[
            0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54,
            0x32, 0x10,
        ]
    );
    for (id, bits) in [
        ("0", 0u32),
        ("-1", u32::MAX),
        ("4294967295", u32::MAX),
        ("-2147483648", 0x80000000),
        ("2147483648", 0x80000000),
        ("16909060", 0x01020304),
    ] {
        let cfg = LaunchConfig::parse("1", "4096x4096x240", KEY, id).unwrap();
        assert_eq!(&cfg.input_iv()[..4], &bits.to_be_bytes());
        assert_eq!(&cfg.input_iv()[4..], &[0; 12]);
    }
}

#[test]
fn rejects_ambiguous_or_invalid_launch_parameters() {
    for app in ["", "0", "2", "+1", "1 "] {
        assert_eq!(
            LaunchConfig::parse(app, MODE, KEY, "1").err(),
            Some(LaunchError::InvalidApp)
        );
    }
    for mode in [
        "",
        "1920x1080",
        "1920x1080x60x1",
        "1920xx60",
        "1920x1080x",
        "1920X1080X60",
        "0x2x1",
        "2x0x1",
        "1921x1080x60",
        "1920x1079x60",
        "4098x2160x60",
        "2x99999x1",
        "1920x1080x0",
        "1920x1080x241",
        "1920x1080x-1",
        "1920x1080x+1",
        "1920x1080x60 ",
    ] {
        assert_eq!(
            LaunchConfig::parse("1", mode, KEY, "1").err(),
            Some(LaunchError::InvalidMode)
        );
    }
    for key in [
        "",
        &KEY[..31],
        &format!("{KEY}0"),
        &format!("+{}", &KEY[1..]),
        &format!("é{}", &KEY[2..]),
        &format!("g{}", &KEY[1..]),
    ] {
        assert_eq!(
            LaunchConfig::parse("1", MODE, key, "0").err(),
            Some(LaunchError::InvalidKey)
        );
    }
    for id in [
        "",
        "-",
        "+1",
        "0 ",
        "123.0",
        "4294967296",
        "-2147483649",
        "0x100",
        "١٢",
    ] {
        assert_eq!(
            LaunchConfig::parse("1", MODE, KEY, id).err(),
            Some(LaunchError::InvalidKeyId)
        );
    }
}

#[test]
fn resume_rotates_keys_and_only_the_owner_can_control_the_desktop() {
    let mut host = Host::default();
    host.start().unwrap();
    assert_eq!(
        host.launch(OWNER, config(KEY), endpoint()).unwrap(),
        r#"<root status_code="200"><gamesession>1</gamesession><sessionUrl0>rtspenc://127.0.0.1:48111</sessionUrl0></root>"#
    );
    let first = host.launch_key().unwrap();
    assert_eq!(
        host.sharing(&first).unwrap().permissions(),
        Permissions::default()
    );
    for peer in [OWNER, OTHER] {
        assert_eq!(
            host.launch(peer, config(NEW_KEY), endpoint()),
            Err(LaunchError::Busy)
        );
    }
    assert_eq!(host.cancel(OTHER), Err(LaunchError::Unauthorized));
    assert_eq!(
        host.resume(OTHER, config(NEW_KEY), endpoint()),
        Err(LaunchError::Unauthorized)
    );
    let reused = LaunchConfig::parse("1", MODE, KEY, "2").unwrap();
    assert_eq!(
        host.resume(OWNER, reused, endpoint()),
        Err(LaunchError::ReusedKey)
    );
    assert_eq!(
        host.active_launch().unwrap().input_key(),
        config(KEY).input_key()
    );
    assert!(host.sharing(&first).is_ok());

    let ipv6 = "[::1]:49999".parse().unwrap();
    let next = LaunchConfig::parse("1", "3840x2160x30", NEW_KEY, "5").unwrap();
    assert_eq!(
        host.resume(OWNER, next, ipv6).unwrap(),
        r#"<root status_code="200"><resume>1</resume><sessionUrl0>rtspenc://[::1]:49999</sessionUrl0></root>"#
    );
    let current = host.active_launch().unwrap();
    assert_eq!(current.input_key(), config(NEW_KEY).input_key());
    assert_eq!(current.width(), 3840);
    assert_eq!(host.disconnect(&first), Err(HostError::StaleSession));
    let second = host.launch_key().unwrap();
    assert_eq!(
        host.sharing(&second).unwrap().permissions(),
        Permissions::default()
    );
    assert_eq!(
        host.cancel(OWNER).unwrap(),
        r#"<root status_code="200"><cancel>1</cancel></root>"#
    );
    assert_eq!(host.status(), Status::Available);
    assert_eq!(host.disconnect(&second), Err(HostError::StaleSession));
    assert!(host.active_launch().is_none());
    assert_eq!(host.cancel(OWNER), Err(LaunchError::NoSession));
}

#[test]
fn bad_endpoints_never_displace_the_active_session() {
    let bad = [
        "127.0.0.1:0",
        "0.0.0.0:47900",
        "[::]:47900",
        "255.255.255.255:47900",
        "239.1.1.1:47900",
        "[ff02::1]:47900",
        "[::ffff:0.0.0.0]:47900",
        "[fe80::1%1]:47900",
    ]
    .map(|s| s.parse().unwrap());
    let mut host = Host::default();
    host.start().unwrap();
    for addr in bad {
        assert_eq!(
            host.launch(OWNER, config(KEY), addr),
            Err(LaunchError::InvalidEndpoint)
        );
        assert_eq!(host.status(), Status::Available);
    }
    host.launch(OWNER, config(KEY), endpoint()).unwrap();
    let first = host.launch_key().unwrap();
    for addr in bad {
        assert_eq!(
            host.resume(OWNER, config(NEW_KEY), addr),
            Err(LaunchError::InvalidEndpoint)
        );
        assert!(host.sharing(&first).is_ok());
    }
}

#[test]
fn stopped_idle_and_unrelated_sessions_cannot_be_resumed_or_cancelled() {
    let mut host = Host::default();
    assert_eq!(
        host.launch(OWNER, config(KEY), endpoint()),
        Err(LaunchError::Stopped)
    );
    assert_eq!(
        host.resume(OWNER, config(KEY), endpoint()),
        Err(LaunchError::Stopped)
    );
    assert_eq!(host.cancel(OWNER), Err(LaunchError::Stopped));
    host.start().unwrap();
    assert_eq!(
        host.resume(OWNER, config(KEY), endpoint()),
        Err(LaunchError::NoSession)
    );
    let other = host.admit(OWNER, Permissions::default(), None).unwrap();
    assert_eq!(
        host.resume(OWNER, config(KEY), endpoint()),
        Err(LaunchError::NoSession)
    );
    assert_eq!(host.cancel(OWNER), Err(LaunchError::NoSession));
    assert!(host.launch_key().is_none());
    host.disconnect(&other).unwrap();
    host.launch(OWNER, config(KEY), endpoint()).unwrap();
    assert!(host.revoke(OWNER));
    assert!(host.active_launch().is_none());
    host.launch(OTHER, config(NEW_KEY), endpoint()).unwrap();
    host.stop();
    assert!(host.active_launch().is_none());
    assert!(host.launch_key().is_none());
}

#[test]
fn old_keys_cannot_restart_transport_counters() {
    let mut host = Host::default();
    host.start().unwrap();
    host.launch(OWNER, config(KEY), endpoint()).unwrap();
    host.resume(OWNER, config(NEW_KEY), endpoint()).unwrap();
    assert_eq!(
        host.resume(OWNER, config(KEY), endpoint()),
        Err(LaunchError::ReusedKey)
    );
    host.cancel(OWNER).unwrap();
    assert_eq!(
        host.launch(OTHER, config(NEW_KEY), endpoint()),
        Err(LaunchError::ReusedKey)
    );
    host.stop();
    host.start().unwrap();
    assert_eq!(
        host.launch(OWNER, config(KEY), endpoint()),
        Err(LaunchError::ReusedKey)
    );
}
