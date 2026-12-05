#![cfg(not(target_arch = "wasm32"))]
//! Wire format of `Circle` (0.5.3).
//!
//! `Circle` has its own decoder (see `circle_struct!` in src/state.rs) so that
//! the contract stays under wasmd's limit of 100 locals per function. These
//! tests pin what that decoder accepts and produces: the format
//! `#[derive(Deserialize)]` defined until 0.5.2.

use std::collections::BTreeSet;

use cosmwasm_std::{from_json, to_json_vec, Addr, Coin, Empty, StdResult, Timestamp, Uint128};
use cw_multi_test::{App, Contract, ContractWrapper, Executor};
use serde_json::{Map, Value};

use safrimba_contract::msg::{CircleResponse, ExecuteMsg, InstantiateMsg, QueryMsg};
use safrimba_contract::state::{
    Circle, DistributionThreshold, EjectionPolicy, PayoutOrderType, RefundMode, Visibility,
};

const SAF: &str = "usaf";
const CONTRIBUTION: u128 = 1_000_000;

fn contract() -> Box<dyn Contract<Empty>> {
    Box::new(ContractWrapper::new(
        safrimba_contract::contract::execute,
        safrimba_contract::contract::instantiate,
        safrimba_contract::contract::query,
    ))
}

/// A circle created through the contract, then with every optional field set
/// and the counters moved off their defaults, so that each field holds a value
/// of its own.
fn full_circle() -> Circle {
    let mut app = App::default();
    let creator = Addr::unchecked("addr_safro_creator");
    app.init_modules(|router, _, storage| {
        router
            .bank
            .init_balance(
                storage,
                &creator,
                vec![Coin {
                    denom: SAF.to_string(),
                    amount: Uint128::new(1_000_000_000),
                }],
            )
            .unwrap();
    });
    let code_id = app.store_code(contract());
    let addr = app
        .instantiate_contract(
            code_id,
            creator.clone(),
            &InstantiateMsg {
                platform_address: Addr::unchecked("addr_safro_platform"),
                platform_fee_percent: 0,
            },
            &[],
            "safrimba",
            None,
        )
        .unwrap();
    app.execute_contract(
        creator,
        addr.clone(),
        &ExecuteMsg::CreateCircle {
            circle_name: "Codec".to_string(),
            circle_description: "wire format".to_string(),
            circle_image: None,
            max_members: 2,
            min_members_required: 2,
            invite_only: true,
            contribution_amount: Uint128::new(CONTRIBUTION),
            denomination: None,
            exit_penalty_percent: 2000,
            late_fee_percent: 500,
            total_cycles: 1,
            cycle_duration_days: 1,
            cycle_duration_seconds: Some(3600),
            start_date: None,
            grace_period_hours: 1,
            grace_period_seconds: Some(600),
            auto_start_when_full: false,
            auto_start_type: None,
            auto_start_date: None,
            payout_order_type: PayoutOrderType::RandomOrder,
            payout_order_list: None,
            auto_payout_enabled: true,
            manual_trigger_enabled: false,
            emergency_stop_enabled: false,
            auto_refund_if_min_not_met: true,
            strict_mode: false,
            visibility: Visibility::Private,
            show_member_identities: true,
            distribution_threshold: None,
            ejection_policy: None,
            co_admin_address: None,
        },
        &[Coin {
            denom: SAF.to_string(),
            amount: Uint128::new(2 * CONTRIBUTION),
        }],
    )
    .unwrap();
    let response: CircleResponse = app
        .wrap()
        .query_wasm_smart(&addr, &QueryMsg::GetCircle { circle_id: 1 })
        .unwrap();

    let at = Timestamp::from_seconds;
    let who = Addr::unchecked;
    let mut c = response.circle;
    c.circle_image = Some("ipfs://image".to_string());
    c.members_list = vec![who("addr_safro_a"), who("addr_safro_b")];
    c.pending_members = vec![who("addr_safro_c")];
    c.members_at_start = Some(2);
    c.cycle_duration_seconds = 3_601;
    c.start_date = Some(at(1_000));
    c.first_cycle_date = Some(at(1_001));
    c.next_payout_date = Some(at(1_002));
    c.end_date = Some(at(1_003));
    c.grace_period_seconds = 601;
    c.auto_start_type = Some("by_date".to_string());
    c.auto_start_date = Some(at(1_004));
    c.payout_order_list = Some(vec![who("addr_safro_b"), who("addr_safro_a")]);
    c.emergency_stop_triggered = true;
    c.escrow_address = Some(who("addr_safro_escrow"));
    c.total_amount_locked = Uint128::new(11);
    c.total_penalties_collected = Uint128::new(12);
    c.total_platform_fees_collected = Uint128::new(13);
    c.total_pending_payouts = Uint128::new(14);
    c.withdrawal_lock = true;
    c.refund_mode = RefundMode::PartialRefund;
    c.creator_lock_amount = Uint128::new(15);
    c.distribution_threshold = Some(DistributionThreshold::MinMembers { count: 2 });
    c.current_cycle_index = 4;
    c.cycles_completed = 1;
    c.members_paid_this_cycle = vec![who("addr_safro_a")];
    c.members_late_this_cycle = vec![who("addr_safro_b")];
    c.ejection_policy = EjectionPolicy::AutoOnly;
    c.co_admin_address = Some(who("addr_safro_coadmin"));
    c.rounds_settled = 3;
    c.paused_secs_total = 42;
    c.paused_at = Some(at(1_005));
    c.carry_pot = Uint128::new(16);
    c.common_pool = Uint128::new(17);
    c.total_distributed = Uint128::new(18);
    c.total_arrears = Uint128::new(19);
    c.closed_at = Some(at(1_006));
    c.end_after_cycle = Some(1);
    c.pause_reason = Some("maintenance".to_string());
    c.comp_pool = Uint128::new(20);
    c
}

fn encode(c: &Circle) -> Map<String, Value> {
    match serde_json::to_value(c).unwrap() {
        Value::Object(map) => map,
        other => panic!("Circle encodes as {other}"),
    }
}

/// Decodes with the contract's JSON codec (serde-json-wasm).
fn decode(map: &Map<String, Value>) -> StdResult<Circle> {
    from_json(serde_json::to_vec(map).unwrap())
}

/// Fields the JSON schema of `Circle` lists as required.
fn required_fields() -> BTreeSet<String> {
    let schema = schemars::schema_for!(Circle);
    let object = schema.schema.object.expect("Circle is a JSON object");
    object.required.into_iter().collect()
}

#[test]
fn every_field_round_trips() {
    let c = full_circle();
    let back: Circle = from_json(to_json_vec(&c).unwrap()).unwrap();
    assert_eq!(back, c);
}

#[test]
fn a_missing_field_fails_exactly_when_the_schema_requires_it() {
    let schema = schemars::schema_for!(Circle);
    let properties: BTreeSet<String> = schema
        .schema
        .object
        .as_ref()
        .expect("Circle is a JSON object")
        .properties
        .keys()
        .cloned()
        .collect();
    let required = required_fields();
    let full = encode(&full_circle());
    let encoded: BTreeSet<String> = full.keys().cloned().collect();
    assert_eq!(encoded, properties, "the full circle encodes every field");

    for key in &properties {
        let mut partial = full.clone();
        partial.remove(key);
        match decode(&partial) {
            Err(err) => {
                assert!(required.contains(key), "`{key}` is optional, yet: {err}");
                assert!(err.to_string().contains("missing field"), "`{key}`: {err}");
            }
            Ok(decoded) => {
                assert!(!required.contains(key), "`{key}` is required, yet decoding succeeds");
                let mut back = encode(&decoded);
                back.remove(key);
                assert_eq!(back, partial, "removing `{key}` changed other fields");
            }
        }
    }
}

#[test]
fn a_v4_object_without_the_optional_fields_decodes_with_defaults() {
    let required = required_fields();
    let mut v4 = encode(&full_circle());
    v4.retain(|key, _| required.contains(key));
    let c = decode(&v4).unwrap();
    assert_eq!(c.engine_version, 0);
    assert_eq!(c.members_at_start, None);
    assert_eq!(c.cycle_duration_seconds, 0);
    assert_eq!(c.ejection_policy, EjectionPolicy::AutoAndAdmin);
    assert_eq!(c.co_admin_address, None);
    assert_eq!(c.paused_at, None);
    assert_eq!(c.comp_pool, Uint128::zero());
}

#[test]
fn unknown_keys_are_ignored_and_duplicate_keys_refused() {
    let mut with_extra = encode(&full_circle());
    with_extra.insert("added_by_a_later_version".to_string(), Value::from(1));
    assert!(decode(&with_extra).is_ok());

    let json = serde_json::to_string(&encode(&full_circle())).unwrap();
    let duplicated = format!("{{\"circle_name\":\"other\",{}", &json[1..]);
    let err = from_json::<Circle>(duplicated.as_bytes()).unwrap_err();
    assert!(err.to_string().contains("duplicate field"), "{err}");
}
