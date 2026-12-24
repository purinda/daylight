use daylight_host::control::{ControlError, Metadata};
use daylight_host::{Host, PeerId, Permissions};

const HOST_ID: [u8; 16] = 0x02468ace_1357_4bdf_bdef_0123456789abu128.to_be_bytes();
const CLIENT: PeerId = PeerId([7; 32]);

fn metadata() -> Metadata {
    Metadata::new(HOST_ID, "Büro & <Lab>", 47984).unwrap()
}

#[test]
fn responses_match_the_swift_client_fixtures_byte_for_byte() {
    let info = metadata();
    let mut host = Host::default();
    host.start().unwrap();
    let anonymous = info.server_info(&host, None).unwrap();
    assert_eq!(
        anonymous.as_bytes(),
        include_bytes!("../../../Tests/DaylightHostingTests/Fixtures/anonymous.xml")
    );
    assert_eq!(
        info.app_list(&host, Some(CLIENT)).unwrap().as_bytes(),
        include_bytes!("../../../Tests/DaylightHostingTests/Fixtures/applist.xml")
    );
    let key = host.admit(CLIENT, Permissions::default(), None).unwrap();
    let paired = info.server_info(&host, Some(CLIENT)).unwrap();
    assert_eq!(
        paired.as_bytes(),
        include_bytes!("../../../Tests/DaylightHostingTests/Fixtures/paired-busy.xml")
    );
    host.disconnect(&key).unwrap();
    assert_eq!(info.server_info(&host, None).unwrap(), anonymous);
}

#[test]
fn every_peer_learns_that_this_is_a_daylight_host() {
    let info = metadata();
    let mut host = Host::default();
    host.start().unwrap();
    for peer in [None, Some(CLIENT)] {
        let xml = info.server_info(&host, peer).unwrap();
        let marker = "<DaylightHostVersion>1</DaylightHostVersion>";
        assert_eq!(xml.matches(marker).count(), 1);
        // The marker says what this host is, and nothing about who asked.
        let paired = format!("<PairStatus>{}</PairStatus>", u8::from(peer.is_some()));
        assert!(xml.contains(&paired));
    }
}

#[test]
fn hevc_main_is_additive_and_requires_a_stream_endpoint() {
    assert!(matches!(
        metadata().with_hevc(),
        Err(ControlError::InvalidPort)
    ));
    let mut host = Host::default();
    host.start().unwrap();
    let info = Metadata::bound(
        HOST_ID,
        "Studio",
        std::net::Ipv4Addr::LOCALHOST,
        47984,
        48010,
    )
    .unwrap()
    .with_hevc()
    .unwrap();
    for peer in [None, Some(CLIENT)] {
        let xml = info.server_info(&host, peer).unwrap();
        assert!(xml.contains("<ServerCodecModeSupport>257</ServerCodecModeSupport>"));
    }
}

#[test]
fn a_session_does_not_grant_anonymous_requests_access() {
    let mut host = Host::default();
    let info = metadata();
    assert_eq!(info.server_info(&host, None), Err(ControlError::Stopped));
    host.start().unwrap();
    assert_eq!(info.app_list(&host, None), Err(ControlError::Unauthorized));
    host.admit(CLIENT, Permissions::default(), None).unwrap();
    assert!(
        info.server_info(&host, None)
            .unwrap()
            .contains("<PairStatus>0</PairStatus>")
    );
    assert_eq!(info.app_list(&host, None), Err(ControlError::Unauthorized));
    host.stop();
    assert_eq!(
        info.server_info(&host, Some(CLIENT)),
        Err(ControlError::Stopped)
    );
    assert_eq!(
        info.app_list(&host, Some(CLIENT)),
        Err(ControlError::Stopped)
    );
}

#[test]
fn reject_unusable_identity_or_name_before_serving_xml() {
    assert!(matches!(
        Metadata::new([0; 16], "Mac", 47984),
        Err(ControlError::InvalidId)
    ));
    assert!(matches!(
        Metadata::new(HOST_ID, "Mac", 0),
        Err(ControlError::InvalidPort)
    ));
    for name in [
        "",
        "  ",
        " Mac",
        "Mac\nPro",
        "x\0y",
        "x\u{202e}y",
        "x\u{ffff}",
        &"é".repeat(129),
    ] {
        assert!(matches!(
            Metadata::new(HOST_ID, name, 47984),
            Err(ControlError::InvalidName)
        ));
    }
    assert!(Metadata::new(HOST_ID, &"é".repeat(128), 47984).is_ok());
}

#[test]
fn discovery_and_launch_use_only_the_configured_ipv4_address() {
    let mut host = Host::default();
    host.start().unwrap();
    assert_eq!(metadata().rtsp_endpoint(), None);
    for ip in ["10.1.2.3", "172.31.240.30", "192.168.30.44"] {
        let info = Metadata::bound(HOST_ID, "Studio", ip.parse().unwrap(), 45323, 52000).unwrap();
        let xml = info.server_info(&host, None).unwrap();
        assert!(xml.contains(&format!("<LocalIP>{ip}</LocalIP>")));
        assert_eq!(
            info.rtsp_endpoint(),
            Some(format!("{ip}:52000").parse().unwrap())
        );
    }
    for ip in [
        "0.0.0.0",
        "127.0.0.2",
        "169.254.4.1",
        "172.32.1.1",
        "224.0.0.1",
        "255.255.255.255",
    ] {
        assert!(matches!(
            Metadata::bound(HOST_ID, "Studio", ip.parse().unwrap(), 45323, 52000),
            Err(ControlError::InvalidAddress)
        ));
    }
}
