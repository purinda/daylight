use daylight_host::{Directions, Host, HostError, PeerId, Permissions, Status};

const CLIENT: PeerId = PeerId([1; 32]);
const OTHER: PeerId = PeerId([2; 32]);

fn grants(bits: u8) -> Permissions {
    Permissions {
        clipboard: Directions {
            send: bits & 1 != 0,
            receive: bits & 2 != 0,
        },
        files: Directions {
            send: bits & 4 != 0,
            receive: bits & 8 != 0,
        },
    }
}

#[test]
fn one_controller_until_disconnect_or_revocation() {
    let mut host = Host::default();
    assert_eq!(host.status(), Status::Stopped);
    assert!(matches!(
        host.admit(CLIENT, grants(15), None),
        Err(HostError::Stopped)
    ));
    host.start().unwrap();
    assert_eq!(host.status(), Status::Available);
    assert_eq!(host.start(), Err(HostError::AlreadyStarted));
    let key = host.admit(CLIENT, grants(15), None).unwrap();
    assert_eq!(host.status(), Status::InSession);
    assert!(matches!(
        host.admit(OTHER, grants(15), None),
        Err(HostError::Busy)
    ));
    assert!(!host.revoke(OTHER));
    assert_eq!(
        host.sharing(&key).unwrap().permissions(),
        Permissions::default()
    );
    assert!(host.revoke(CLIENT));
    assert_eq!(host.status(), Status::Available);
    assert_eq!(host.disconnect(&key), Err(HostError::StaleSession));
}

#[test]
fn callbacks_cannot_cross_session_or_instance_boundaries() {
    let mut host = Host::default();
    let mut other = Host::default();
    host.start().unwrap();
    other.start().unwrap();
    let first = host.admit(CLIENT, grants(15), Some(grants(15))).unwrap();
    let foreign = other.admit(CLIENT, grants(15), Some(grants(15))).unwrap();
    assert!(matches!(
        host.sharing(&foreign),
        Err(HostError::StaleSession)
    ));
    host.disconnect(&first.clone()).unwrap();
    let second = host.admit(CLIENT, grants(0), Some(grants(15))).unwrap();
    assert_eq!(host.disconnect(&first), Err(HostError::StaleSession));
    assert_eq!(host.sharing(&second).unwrap().permissions(), grants(0));
    host.stop();
    host.stop();
    assert_eq!(host.status(), Status::Stopped);
    host.start().unwrap();
    let third = host.admit(CLIENT, grants(15), Some(grants(15))).unwrap();
    assert!(matches!(
        host.sharing(&second),
        Err(HostError::StaleSession)
    ));
    host.sharing(&third).unwrap().disable();
    assert_eq!(host.sharing(&third).unwrap().permissions(), grants(0));
    assert_eq!(host.status(), Status::InSession);
}

#[test]
fn all_direction_combinations_require_complementary_consent() {
    let mut host = Host::default();
    host.start().unwrap();
    for local in 0..16 {
        for peer in 0..16 {
            let key = host
                .admit(CLIENT, grants(local), Some(grants(peer)))
                .unwrap();
            let reversed = ((peer & 0b1010) >> 1) | ((peer & 0b0101) << 1);
            assert_eq!(
                host.sharing(&key).unwrap().permissions(),
                grants(local & reversed)
            );
            host.disconnect(&key).unwrap();
        }
    }
}
