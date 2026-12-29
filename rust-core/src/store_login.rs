//! The sign-in a store goes on with by itself.
//!
//! A developer-portal token works only with the anisette identity it was
//! issued to, so an app that takes the token over has to be able to show that
//! identity too. The one iLoader X signs in with often isn't one it can show:
//!
//! - made on this iPhone (Settings › Anisette Server), it works in no other app;
//! - made with a server, SideStore 0.7.0 shows it as another machine, since it
//!   sends the identifier as hexadecimal digits (`MadeFor::SideStore`);
//! - it may come from a server that isn't on SideStore's list, or have been
//!   made as another Mac than the one SideStore says it is.
//!
//! So the store gets a sign-in of its own: the same Apple ID, signed in once
//! more through a server of SideStore's list, with an identity made as that
//! app shows it. It lives in a folder of its own beside iLoader X's, identity
//! and session alike, so neither gets in the other's way, and the password and
//! the code are asked for once.

use std::ffi::{c_char, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};

use base64::{prelude::BASE64_STANDARD, Engine as _};
use isideload::{
    anisette::{remote_v3::{MadeFor, MADE_FOR_KEY}, SERIAL},
    util::{fs_storage::FsStorage, storage::SideloadingStorage},
};
use serde::Serialize;

use crate::account::{identity_with, make_2fa, opt, TwoFaCtx, TwoFactorCb};
use crate::apple_session::{self, Keep};
use crate::error_text::report_text;
use crate::ffi_util::cstr;

/// The app that goes on with the sign-in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Store {
    SideStore,
    /// Shows an identity as iLoader X does.
    Madeira,
}

impl Store {
    const ALL: [Store; 2] = [Store::SideStore, Store::Madeira];

    fn name(self) -> &'static str {
        match self {
            Store::SideStore => MadeFor::SIDESTORE,
            Store::Madeira => "madeira",
        }
    }

    fn named(name: &str) -> Option<Store> {
        Store::ALL.into_iter().find(|s| s.name() == name)
    }

    /// Where its identities and sessions are kept.
    fn folder(self, storage_dir: &Path) -> PathBuf {
        storage_dir.join(format!("signin_for_{}", self.name()))
    }

    /// `folder`, saying which app its identities are made for.
    fn open_folder(self, storage_dir: &Path) -> Result<PathBuf, String> {
        let folder = self.folder(storage_dir);
        let storage = FsStorage::new(folder.clone());
        if !matches!(storage.retrieve(MADE_FOR_KEY), Ok(Some(kept)) if kept == self.name()) {
            storage
                .store(MADE_FOR_KEY, self.name())
                .map_err(|e| format!("couldn't keep the store's sign-in: {}", report_text(&e)))?;
        }
        Ok(folder)
    }
}

/// The stores' folders in `storage_dir`, there or not.
pub(crate) fn folders(storage_dir: &Path) -> [PathBuf; 2] {
    Store::ALL.map(|s| s.folder(storage_dir))
}

/// What the store is handed of it. No password.
#[derive(Serialize, Debug, PartialEq)]
struct StoreAccount {
    /// The anisette server it was made with, which the store has to go on
    /// asking.
    server: String,
    adsid: String,
    token: String,
    /// Unix seconds of the token's expiry as Apple stated it; 0 if it gave none.
    token_expires: u64,
    /// base64 of the identity's 16 bytes, and of its `adi.pb`.
    anisette_identifier: String,
    anisette_adi_pb: String,
    /// The serial number that identity was made with, empty for none:
    /// SideStore says one at each sign-in.
    anisette_serial: String,
}

/// Why there's no sign-in to hand over, by `si_store_account`'s code.
#[derive(Debug, PartialEq)]
enum Refusal {
    Failed(String),
    /// None was ever made for this Apple ID, or it was signed out.
    NoneKept,
    /// One was, and Apple ended it or it's about to.
    Ended,
}

impl Refusal {
    /// `had_one` is whether one was kept before trying.
    fn of(error: String, had_one: bool) -> Self {
        match (error == apple_session::PASSWORD_NEEDED, had_one) {
            (true, true) => Refusal::Ended,
            (true, false) => Refusal::NoneKept,
            _ => Refusal::Failed(error),
        }
    }

    fn code_and_text(self) -> (i32, String) {
        match self {
            Refusal::Failed(why) => (1, why),
            Refusal::NoneKept => (3, apple_session::PASSWORD_NEEDED.into()),
            Refusal::Ended => (4, "the kept sign-in has ended: the password is needed".into()),
        }
    }
}

/// Set `*out_json` to the [`StoreAccount`] `store` ("sidestore" or "madeira")
/// goes on with, signed in to with `password` unless one is kept. Without a
/// password only a kept one is handed over: 3 when there's none, 4 when it has
/// ended. `anisette_url` NULL or empty is the kept one's server.
///
/// # Safety
/// The string arguments must be null or valid C strings, the out pointers
/// valid.
#[allow(clippy::too_many_arguments)]
pub unsafe fn store_account(
    store: *const c_char,
    apple_id: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    storage_dir: *const c_char,
    twofa_cb: TwoFactorCb,
    ctx: *mut c_void,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let store = opt(store, "");
    let password = opt(password, "");
    let url = opt(anisette_url, "");
    let storage_dir = opt(storage_dir, ".");
    let apple_id = apple_session::normalize_id(&opt(apple_id, ""));
    let twofa = make_2fa(twofa_cb, TwoFaCtx(ctx));

    let result = catch_unwind(AssertUnwindSafe(|| {
        let store = Store::named(&store).ok_or_else(|| Refusal::Failed(format!("unknown store: {store}")))?;
        let kept = apple_session::kept_server(&store.folder(Path::new(&storage_dir)), &apple_id);
        let url = match (url.is_empty(), &kept) {
            (false, _) => url,
            (true, Some(server)) if !server.is_empty() => server.clone(),
            _ => return Err(Refusal::NoneKept),
        };
        let folder = store.open_folder(Path::new(&storage_dir)).map_err(Refusal::Failed)?;
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|e| Refusal::Failed(format!("failed to start runtime: {e}")))?;
        let (dev, _) = rt
            .block_on(apple_session::open(
                &apple_id,
                &password,
                &url,
                &folder,
                Keep::ForStore,
                twofa,
                "The store's sign-in",
            ))
            .map_err(|e| Refusal::of(e, kept.is_some()))?;
        // The identity this very sign-in used: the token works with no other.
        let (state, adi_pb) = identity_with(&FsStorage::new(folder), &url).map_err(Refusal::Failed)?;
        let token = dev.token();
        serde_json::to_string(&StoreAccount {
            server: url,
            adsid: dev.adsid().to_string(),
            token: token.token.clone(),
            token_expires: apple_session::stated_expiry(token.expiry).unwrap_or(0),
            anisette_identifier: BASE64_STANDARD.encode(state.keychain_identifier),
            anisette_adi_pb: BASE64_STANDARD.encode(adi_pb),
            // The first ones made for a store didn't keep it: all had this one.
            anisette_serial: state.serial_number.unwrap_or_else(|| SERIAL.into()),
        })
        .map_err(|e| Refusal::Failed(format!("serialize the store's account: {e}")))
    }));

    match result {
        Ok(Ok(json)) => {
            *out_json = cstr(json);
            0
        }
        Ok(Err(refusal)) => {
            let (code, text) = refusal.code_and_text();
            *out_error = cstr(text);
            code
        }
        Err(_) => {
            *out_error = cstr("panic during the store's sign-in");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{CStr, CString};

    fn temp(name: &str) -> PathBuf {
        std::env::temp_dir().join(format!("si-store-login-{name}-{}", std::process::id()))
    }

    #[test]
    fn each_store_has_a_folder_that_says_whose_identities_it_holds() {
        let dir = temp("folders");
        let [sidestore, madeira] = folders(&dir);
        assert_ne!(sidestore, madeira);
        for (store, folder) in Store::ALL.into_iter().zip([sidestore, madeira]) {
            assert_eq!(Store::named(store.name()), Some(store));
            assert_eq!(store.open_folder(&dir).unwrap(), folder);
            assert_eq!(std::fs::read_to_string(folder.join(MADE_FOR_KEY)).unwrap(), store.name());
        }
        assert_eq!(Store::named("altstore"), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_missing_sign_in_is_told_from_one_that_ended_or_failed() {
        let needed = || apple_session::PASSWORD_NEEDED.to_string();
        assert_eq!(Refusal::of(needed(), false).code_and_text().0, 3);
        assert_eq!(Refusal::of(needed(), true).code_and_text().0, 4);
        assert_eq!(Refusal::of("login failed: x".into(), true).code_and_text(), (1, "login failed: x".into()));
    }

    #[test]
    fn asked_without_a_password_it_signs_in_nowhere() {
        let dir = temp("none");
        let c = |s: &str| CString::new(s).unwrap();
        let ask = |store: &str| unsafe {
            let (mut json, mut error) = (std::ptr::null_mut(), std::ptr::null_mut());
            let (store, id, dir) = (c(store), c("a@b.c"), c(dir.to_str().unwrap()));
            let rc = store_account(
                store.as_ptr(), id.as_ptr(), std::ptr::null(), std::ptr::null(), dir.as_ptr(),
                None, std::ptr::null_mut(), &mut json, &mut error,
            );
            let text = CStr::from_ptr(error).to_string_lossy().into_owned();
            drop(CString::from_raw(error));
            (rc, json.is_null(), text)
        };
        assert_eq!(ask("sidestore"), (3, true, apple_session::PASSWORD_NEEDED.into()));
        assert_eq!(ask("altstore").0, 1);
        assert!(!dir.exists(), "nothing is written for it");
    }
}
