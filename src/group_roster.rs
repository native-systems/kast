//! Who is in a group, and who may change that.
//!
//! Nobody keeps the list. The creator and the admins they appoint make
//! statements, each signed with its author's key in the group, and every
//! member keeps and passes on all of them. Whoever has the same statements
//! comes to the same list, in whatever order they arrived, so it does not
//! matter who is online, or whether two admins act at once:
//!
//! - only the creator appoints admins and takes that back;
//! - a removal holds for good: whoever comes back is a new member;
//! - an admin removes members, not other admins or the creator;
//! - of an admin who is one no longer, only what the creator had seen counts.
//!
//! The app has the same in app/lib/group_roster.dart, and both have the same
//! test.

use super::group_keys::{member_tag, GROUP_DOMAIN};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

/// The most statements kept: far more than a group comes to
const MAX_STATEMENTS: usize = 512;

fn is_tag(text: &str) -> bool {
    text.len() == 16 && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn is_zero(n: &u64) -> bool {
    *n == 0
}

/// One signed statement
#[derive(Serialize, Deserialize, Debug, Clone, Default)]
pub struct Statement {
    /// The tag of who says it
    pub a: String,
    /// "add", "remove", "admin" or "demote"
    pub t: String,
    /// Grows with every statement of its author
    pub c: u64,
    /// All but remove: the member's signing key
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub i: String,
    /// add: the member's record at the time
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub h: String,
    /// remove: the member's tag
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub m: String,
    /// demote: the last of the subject's own statements that still count
    #[serde(default, skip_serializing_if = "is_zero")]
    pub u: u64,
    /// add: what the member is called
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub n: String,
    /// The signature, base64
    #[serde(default)]
    pub s: String,
}

impl Statement {
    /// Whether it is one that can be used; its signature is not checked here
    pub fn is_sound(&self) -> bool {
        // Lengths as the app counts them, in UTF-16
        let fits = is_tag(&self.a)
            && (1..=1 << 50).contains(&self.c)
            && self.u <= 1 << 50
            && self.n.encode_utf16().count() <= 200
            && self.h.len() <= 200
            && self.i.len() <= 100
            && !self.h.contains('|')
            && !self.i.contains('|')
            && self.s.len() <= 100;
        fits && match self.t.as_str() {
            "add" => !self.i.is_empty() && !self.h.is_empty(),
            "admin" | "demote" => !self.i.is_empty(),
            "remove" => is_tag(&self.m),
            _ => false,
        }
    }

    /// Whom it is about
    pub fn about(&self) -> String {
        if self.m.is_empty() {
            member_tag(&self.i)
        } else {
            self.m.clone()
        }
    }

    /// What the signature is over. The name is last: nothing else can hold
    /// the character between them.
    pub fn text(&self, gid: &str) -> String {
        let Self { a, t, c, i, h, m, u, n, .. } = self;
        format!("{GROUP_DOMAIN}|say|{gid}|{a}|{c}|{t}|{i}|{h}|{m}|{u}|{n}")
    }

    fn slot(&self) -> String {
        let kind = if self.t == "demote" { "admin" } else { &self.t };
        format!("{kind}|{}|{}", self.a, self.about())
    }
}

/// A member as the statements have it
#[derive(Debug, Clone, PartialEq)]
pub struct Listed {
    pub public: String,
    pub head: String,
    pub name: String,
}

/// The statements of a group, and what follows from them
#[derive(Serialize, Deserialize, Clone, Default)]
pub struct Roster {
    /// The creator's signing key: where all authority comes from
    #[serde(rename = "by")]
    pub creator: String,
    /// The last statement of each author about each member, kind by kind
    #[serde(default, rename = "say")]
    said: BTreeMap<String, Statement>,
}

impl Roster {
    pub fn new(creator: &str) -> Self {
        Self { creator: creator.to_owned(), said: BTreeMap::new() }
    }

    pub fn creator_tag(&self) -> String {
        member_tag(&self.creator)
    }

    pub fn statements(&self) -> impl Iterator<Item = &Statement> {
        self.said.values()
    }

    /// Add a statement of our own, or one that was checked. Whether it is
    /// news: not if a later one of the same author on the same matter is here.
    pub fn say(&mut self, s: Statement) -> bool {
        let slot = s.slot();
        match self.said.get(&slot) {
            Some(had) if (had.c, &had.s) >= (s.c, &s.s) => return false,
            None if self.said.len() >= MAX_STATEMENTS => return false,
            _ => {}
        }
        self.said.insert(slot, s);
        true
    }

    /// The creator's last word on whether `tag` is an admin
    fn standing(&self, tag: &str) -> Option<&Statement> {
        self.said.get(&format!("admin|{}|{tag}", self.creator_tag()))
    }

    pub fn is_admin(&self, tag: &str) -> bool {
        tag == self.creator_tag()
            || self.standing(tag).is_some_and(|s| s.t == "admin") && !self.is_gone(tag)
    }

    fn counts(&self, s: &Statement) -> bool {
        if s.a == self.creator_tag() {
            return true;
        }
        match self.standing(&s.a) {
            Some(standing) if standing.t == "admin" => true,
            Some(standing) => s.c <= standing.u,
            None => false,
        }
    }

    /// Whether `tag` was removed
    pub fn is_gone(&self, tag: &str) -> bool {
        let creator = self.creator_tag();
        if tag == creator {
            return false;
        }
        if self.said.contains_key(&format!("remove|{creator}|{tag}")) {
            return true;
        }
        if self.standing(tag).is_some_and(|s| s.t == "admin") {
            return false;
        }
        self.said.values().any(|s| s.t == "remove" && s.m == tag && self.counts(s))
    }

    /// Everyone who is in the group, by tag
    pub fn members(&self) -> BTreeMap<String, Listed> {
        let creator = self.creator_tag();
        let mut best: BTreeMap<String, &Statement> = BTreeMap::new();
        for s in self.said.values().filter(|s| s.t == "add" && self.counts(s)) {
            let tag = s.about();
            // Only the creator speaks of the creator
            if tag == creator && s.a != creator {
                continue;
            }
            if best.get(&tag).is_none_or(|had| (s.c, &s.a) > (had.c, &had.a)) {
                best.insert(tag, s);
            }
        }
        best.into_iter()
            .filter(|(tag, _)| !self.is_gone(tag))
            .map(|(tag, s)| {
                (tag, Listed { public: s.i.clone(), head: s.h.clone(), name: s.n.clone() })
            })
            .collect()
    }

    /// Take what another member passed on, as far as `verify` finds each
    /// signed by whoever it names. Whether anything was news.
    pub fn merge(
        &mut self,
        given: Vec<Statement>,
        verify: impl Fn(&str, &str, &str) -> bool,
        gid: &str,
    ) -> bool {
        let creator = self.creator_tag();
        // The creator's first: they say whose the others have to be
        let (first, then): (Vec<_>, Vec<_>) =
            given.into_iter().filter(Statement::is_sound).partition(|s| s.a == creator);
        let mut news = false;
        for s in first.into_iter().chain(then) {
            if self.said.get(&s.slot()).is_some_and(|had| had.s == s.s) {
                continue;
            }
            let key = if s.a == creator {
                Some(self.creator.clone())
            } else if s.t == "admin" || s.t == "demote" {
                None
            } else {
                self.standing(&s.a).map(|standing| standing.i.clone())
            };
            if key.is_some_and(|key| verify(&key, &s.text(gid), &s.s)) {
                news |= self.say(s);
            }
        }
        news
    }

    /// The last statement of `author`'s that is here
    pub fn last_count(&self, author: &str) -> u64 {
        self.said.values().filter(|s| s.a == author).map(|s| s.c).max().unwrap_or(0)
    }

    /// The same for everyone who has the same statements and `heads`, the
    /// members' records by tag
    pub fn digest(&self, heads: &BTreeMap<String, String>) -> String {
        let mut all: Vec<String> = self.said.values().map(|s| s.s.clone()).collect();
        all.extend(heads.iter().map(|(tag, head)| format!("{tag}={head}")));
        all.sort();
        data_encoding::HEXLOWER.encode(&Sha256::digest(all.join("\n"))[..16])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sign(key: &str, text: &str) -> String {
        data_encoding::HEXLOWER.encode(&Sha256::digest(format!("{key}/{text}")))
    }

    fn say_as(key: &str, by: &str, c: u64, t: &str, about: &str, u: u64) -> Statement {
        let mut s = Statement { a: member_tag(by), t: t.into(), c, u, ..Default::default() };
        if t == "remove" {
            s.m = member_tag(about);
        } else {
            s.i = about.into();
        }
        if t == "add" {
            s.h = format!("record of {about}");
            s.n = about.into();
        }
        s.s = sign(key, &s.text("gid"));
        s
    }

    fn say(by: &str, c: u64, t: &str, about: &str) -> Statement {
        say_as(by, by, c, t, about, 0)
    }

    /// The names these statements lead to, the same in every order
    fn list(more: &[Statement]) -> (Roster, Vec<String>) {
        let mut all = vec![
            say("ann", 1, "add", "ann"),
            say("ann", 2, "add", "ben"),
            say("ann", 3, "admin", "ben"),
            say("ben", 1, "add", "cal"),
        ];
        all.extend_from_slice(more);
        let mut last: Option<(Roster, Vec<String>)> = None;
        for turn in 0..all.len() {
            all.rotate_left(1);
            if turn % 2 == 1 {
                all.reverse();
            }
            let mut r = Roster::new("ann");
            // One at a time, each perhaps before what makes it valid: twice
            for s in all.iter().chain(&all) {
                r.merge(vec![s.clone()], |key, text, sig| sig == sign(key, text), "gid");
            }
            let names: Vec<String> = r.members().into_values().map(|m| m.name).collect();
            if let Some((had, before)) = &last {
                assert_eq!(*before, names);
                assert_eq!(had.digest(&BTreeMap::new()), r.digest(&BTreeMap::new()));
            }
            last = Some((r, names));
        }
        let (r, mut names) = last.unwrap();
        names.sort();
        (r, names)
    }

    #[test]
    fn the_text_signed_is_the_same_as_the_apps() {
        assert_eq!(member_tag("ann"), "aab255384c23e9bc");
        assert_eq!(
            say_as("ann", "ann", 7, "demote", "ben", 4).text("gid"),
            "kast-g3|say|gid|aab255384c23e9bc|7|demote|ben|||4|"
        );
    }

    #[test]
    fn an_admin_adds_and_removes_and_nobody_else_does() {
        let (r, names) = list(&[]);
        assert_eq!(names, ["ann", "ben", "cal"]);
        assert!(r.is_admin(&member_tag("ben")) && !r.is_admin(&member_tag("cal")));
        assert_eq!(list(&[say("ben", 2, "remove", "cal")]).1, ["ann", "ben"]);
        let (r, names) = list(&[
            say("cal", 1, "add", "dee"),
            say("cal", 2, "admin", "cal"),
            say("cal", 3, "remove", "ben"),
            say("eve", 1, "add", "eve"),
            say_as("cal", "ann", 9, "add", "eve", 0),
            say("ben", 9, "admin", "eve"),
            say_as("ben", "ben", 10, "demote", "ann", 1),
            say("ben", 11, "remove", "ann"),
        ]);
        assert_eq!(names, ["ann", "ben", "cal"]);
        assert!(r.is_admin(&member_tag("ann")));
    }

    #[test]
    fn a_removal_holds_and_two_at_once_both_count() {
        let gone = [
            say("ben", 2, "remove", "cal"),
            say("ben", 3, "add", "cal"),
            say("ann", 9, "add", "cal"),
        ];
        assert_eq!(list(&gone).1, ["ann", "ben"]);
        let both = [
            say("ann", 4, "add", "dee"),
            say("ann", 5, "admin", "dee"),
            say("ben", 2, "add", "eve"),
            say("ben", 3, "remove", "cal"),
            say("dee", 1, "remove", "eve"),
            // but admins do not remove each other
            say("ben", 4, "remove", "dee"),
            say("dee", 2, "remove", "ben"),
        ];
        assert_eq!(list(&both).1, ["ann", "ben", "dee"]);
    }

    #[test]
    fn of_a_former_admin_only_what_the_creator_had_seen_counts() {
        let demote = say_as("ann", "ann", 4, "demote", "ben", 1);
        let more = [demote.clone(), say("ben", 2, "add", "eve"), say("ben", 3, "remove", "cal")];
        let (r, names) = list(&more);
        assert_eq!(names, ["ann", "ben", "cal"]);
        assert!(!r.is_admin(&member_tag("ben")));
        assert_eq!(list(&[demote, say("ann", 5, "remove", "ben")]).1, ["ann", "cal"]);
    }

    #[test]
    fn what_is_not_a_statement_is_left_out() {
        let good = say("ann", 2, "add", "ben");
        assert!(good.is_sound());
        let changes: [fn(&mut Statement); 7] = [
            |s| s.a = "ann".into(),
            |s| s.t = "dance".into(),
            |s| s.c = 0,
            |s| s.h = "a|b".into(),
            |s| s.n = "n".repeat(201),
            |s| s.i.clear(),
            |s| s.c = 1 << 51,
        ];
        for change in changes {
            let mut bad = good.clone();
            change(&mut bad);
            assert!(!bad.is_sound());
        }
    }
}
