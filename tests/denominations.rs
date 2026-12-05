#![cfg(not(target_arch = "wasm32"))]
//! Payment-token allow-list of `CreateCircle` (0.5.2: Injective USDC on mainnet).

use cosmwasm_std::{Addr, Coin, Empty, Uint128};
use cw_multi_test::{App, Contract, ContractWrapper, Executor};

use safrimba_contract::msg::{CircleResponse, ExecuteMsg, InstantiateMsg, QueryMsg};
use safrimba_contract::state::{PayoutOrderType, Visibility};

const SAF: &str = "usaf";
const USDC_INJECTIVE_MAINNET: &str =
    "ibc/1E180C085A3A2688CDF2A781E5990BE8AA92CE69CB62A8CC6BB9F5EE17DD5C38";
const USDC_NOBLE_TESTNET: &str =
    "ibc/FC6C34533ECF1AAD296E41A70D8F16089E90D436904B56EDE19342D6DE172B82";
const USDC_NOBLE_MAINNET_FORMER: &str =
    "ibc/8E27BA2D5493AF5636760E354E46004562C46AB7EC0CC4C1CA14E9E20E2545B5";

const CONTRIBUTION: u128 = 1_000_000;
const CREATOR_LOCK: u128 = 2 * CONTRIBUTION;

fn contract() -> Box<dyn Contract<Empty>> {
    Box::new(ContractWrapper::new(
        safrimba_contract::contract::execute,
        safrimba_contract::contract::instantiate,
        safrimba_contract::contract::query,
    ))
}

fn coin(denom: &str, amount: u128) -> Coin {
    Coin {
        denom: denom.to_string(),
        amount: Uint128::new(amount),
    }
}

fn create_msg(denomination: Option<&str>) -> ExecuteMsg {
    ExecuteMsg::CreateCircle {
        circle_name: "Denom".to_string(),
        circle_description: "allow-list".to_string(),
        circle_image: None,
        max_members: 2,
        min_members_required: 2,
        invite_only: true,
        contribution_amount: Uint128::new(CONTRIBUTION),
        denomination: denomination.map(str::to_string),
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
    }
}

/// Fresh contract instance; the creator holds every denom used below.
fn setup() -> (App, Addr, Addr) {
    let mut app = App::default();
    let creator = Addr::unchecked("addr_safro_creator");
    let platform = Addr::unchecked("addr_safro_platform");
    app.init_modules(|router, _, storage| {
        router
            .bank
            .init_balance(
                storage,
                &creator,
                vec![
                    coin(SAF, 1_000_000_000),
                    coin(USDC_INJECTIVE_MAINNET, 1_000_000_000),
                    coin(USDC_NOBLE_TESTNET, 1_000_000_000),
                    coin(USDC_NOBLE_MAINNET_FORMER, 1_000_000_000),
                    coin("uatom", 1_000_000_000),
                ],
            )
            .unwrap();
    });
    let code_id = app.store_code(contract());
    let addr = app
        .instantiate_contract(
            code_id,
            creator.clone(),
            &InstantiateMsg {
                platform_address: platform,
                platform_fee_percent: 0,
            },
            &[],
            "safrimba",
            None,
        )
        .unwrap();
    (app, creator, addr)
}

fn denomination_of(app: &App, contract: &Addr) -> String {
    let r: CircleResponse = app
        .wrap()
        .query_wasm_smart(contract, &QueryMsg::GetCircle { circle_id: 1 })
        .unwrap();
    r.circle.denomination
}

fn create_ok(denomination: Option<&str>, lock_denom: &str) -> String {
    let (mut app, creator, contract) = setup();
    app.execute_contract(
        creator,
        contract.clone(),
        &create_msg(denomination),
        &[coin(lock_denom, CREATOR_LOCK)],
    )
    .unwrap_or_else(|e| panic!("create with {denomination:?} failed: {e:#}"));
    denomination_of(&app, &contract)
}

fn create_err(denomination: Option<&str>, lock_denom: &str) -> String {
    let (mut app, creator, contract) = setup();
    let err = app
        .execute_contract(
            creator,
            contract,
            &create_msg(denomination),
            &[coin(lock_denom, CREATOR_LOCK)],
        )
        .unwrap_err();
    format!("{err:#}")
}

#[test]
fn saf_is_the_default_and_explicit_choice() {
    assert_eq!(create_ok(None, SAF), SAF);
    assert_eq!(create_ok(Some(""), SAF), SAF);
    assert_eq!(create_ok(Some(SAF), SAF), SAF);
}

#[test]
fn injective_usdc_is_the_mainnet_usdc() {
    assert_eq!(
        create_ok(Some(USDC_INJECTIVE_MAINNET), USDC_INJECTIVE_MAINNET),
        USDC_INJECTIVE_MAINNET
    );
}

#[test]
fn noble_usdc_stays_accepted_on_testnet() {
    assert_eq!(
        create_ok(Some(USDC_NOBLE_TESTNET), USDC_NOBLE_TESTNET),
        USDC_NOBLE_TESTNET
    );
}

#[test]
fn former_noble_mainnet_usdc_is_refused_for_new_circles() {
    let msg = create_err(Some(USDC_NOBLE_MAINNET_FORMER), USDC_NOBLE_MAINNET_FORMER);
    assert!(msg.contains("is not supported"), "unexpected error: {msg}");
    assert!(
        msg.contains(USDC_INJECTIVE_MAINNET),
        "the error should name the accepted USDC: {msg}"
    );
}

#[test]
fn unknown_denoms_are_refused() {
    let msg = create_err(Some("uatom"), "uatom");
    assert!(msg.contains("is not supported"), "unexpected error: {msg}");
}

#[test]
fn creator_lock_must_be_in_the_circle_denom() {
    // Injective USDC circle, but the lock is sent in SAF.
    let msg = create_err(Some(USDC_INJECTIVE_MAINNET), SAF);
    assert!(!msg.is_empty());
}
