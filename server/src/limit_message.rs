//! Claude Code 用完額度時寫進紀錄的那一句（「You've hit your session limit · resets 10:40pm
//! (America/Los_Angeles)」）：認出是哪個時間窗、什麼時候重設。
//!
//! statusLine 只回報 5 小時與每週的額度，某個模型自己的額度（Opus、Fable…）只有用完時這一句，
//! 所以也記下來（見 quota.rs）。只認得出來的才算，認不出來寧可不記。

use std::sync::OnceLock;

/// 用完的時間窗與重設時間（Unix 秒；看不出來時是 None）。
#[derive(Debug, PartialEq)]
pub struct Hit {
    pub kind: String,
    pub resets_at: Option<u64>,
}

/// `at` 是這句寫下的時間（毫秒）：沒寫日期的重設時刻取這之後的第一次。
pub fn parse(text: &str, at: u64) -> Option<Hit> {
    parse_with(text, at, local_zone(), &crate::usage::local_offset)
}

fn parse_with(text: &str, at: u64, zone: Option<&str>, offset: &dyn Fn(i64) -> i64) -> Option<Hit> {
    let rest = text.split_once("hit your ")?.1;
    let what = rest.split(['·', '.']).next()?;
    let what = what.split_once(" limit").map_or(what, |(what, _)| what);
    let kind = kind_of(what.trim())?;
    let resets_at = rest
        .split_once("resets ")
        .and_then(|(_, when)| reset_time(when.trim(), at, zone, offset));
    Some(Hit { kind, resets_at })
}

/// 「session」是 5 小時、「weekly」是每週；大寫開頭的字是模型（「Opus」「Fable」）；
/// 花費上限與團隊預算都算花費上限。
fn kind_of(what: &str) -> Option<String> {
    let lower = what.to_ascii_lowercase();
    if lower.contains("spend") || lower.contains("budget") {
        return Some("spend_limit".into());
    }
    let model = what.split_whitespace().find(|word| {
        word.chars()
            .next()
            .is_some_and(|first| first.is_ascii_uppercase())
            && word.chars().all(|letter| letter.is_ascii_alphabetic())
            && !matches!(
                word.to_ascii_lowercase().as_str(),
                "session" | "weekly" | "daily" | "monthly" | "usage" | "plan"
            )
    });
    if let Some(model) = model {
        return Some(format!("seven_day_{}", model.to_ascii_lowercase()));
    }
    match lower.as_str() {
        "session" | "5-hour" | "5 hour" | "five-hour" | "five hour" => Some("five_hour".into()),
        "weekly" => Some("seven_day".into()),
        _ => None,
    }
}

const MONTHS: [&str; 12] = [
    "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
];
/// 從星期日算起。
const WEEKDAYS: [&str; 7] = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"];

/// 「10:40pm (America/Los_Angeles)」「Oct 23, 2am (…)」「Thu 9am (…)」換成 Unix 秒。括號裡的時區
/// 跟這台機器的不同時算不出來（標準函式庫沒有時區資料），傳回 None。
fn reset_time(when: &str, at: u64, zone: Option<&str>, offset: &dyn Fn(i64) -> i64) -> Option<u64> {
    let (when, named) = match when.split_once('(') {
        Some((when, rest)) => (when.trim(), rest.split(')').next().map(str::trim)),
        None => (when, None),
    };
    if named.is_some_and(|named| Some(named) != zone) {
        return None;
    }
    let (mut month, mut day, mut weekday, mut clock, mut later) = (None, None, None, None, 0);
    for token in when
        .split(|letter: char| letter.is_whitespace() || letter == ',')
        .filter(|token| !token.is_empty())
    {
        let lower = token.to_ascii_lowercase();
        if lower == "at" || lower == "on" {
            continue;
        }
        if let Some(time) = clock_of(&lower) {
            clock = Some(time);
        } else if lower == "tomorrow" {
            later = 1;
        } else if lower == "today" {
            later = 0;
        } else if let Some(index) = WEEKDAYS.iter().position(|name| lower.starts_with(name)) {
            weekday = Some(index as i64);
        } else if let Some(index) = MONTHS.iter().position(|name| lower.starts_with(name)) {
            month = Some(index as i64 + 1);
        } else if let Ok(number) = lower.parse::<i64>() {
            if month.is_none() || !(1..=31).contains(&number) {
                return None;
            }
            day = Some(number);
        } else {
            return None;
        }
    }
    let (hour, minute) = clock?;
    let now = (at / 1000) as i64;
    let today = (now + offset(now)).div_euclid(86_400);
    // 某一天的那個時刻（本機時間）換成 Unix 秒：先用當下的時差猜，再用猜到的時刻的時差（跨夏令時間）。
    let instant = |day: i64| {
        let wall = day * 86_400 + hour * 3_600 + minute * 60;
        wall - offset(wall - offset(wall))
    };
    let resets = match (month, weekday) {
        (Some(month), _) => {
            let day = day?;
            let (year, _, _) = civil_from_days(today);
            let mut date = crate::transcript::days_from_civil(year, month, day);
            // 年底寫「Jan 2」是明年。
            if date < today - 180 {
                date = crate::transcript::days_from_civil(year + 1, month, day);
            }
            instant(date)
        }
        (None, Some(weekday)) => {
            // 1970-01-01 是星期四。
            let date = today + (weekday - (today + 4).rem_euclid(7)).rem_euclid(7);
            let first = instant(date);
            if first > now {
                first
            } else {
                instant(date + 7)
            }
        }
        (None, None) => {
            let first = instant(today + later);
            if first > now || later > 0 {
                first
            } else {
                instant(today + 1)
            }
        }
    };
    u64::try_from(resets).ok()
}

/// 「10:40pm」「2am」「14:00」；只有數字（可能是日期）不算。
fn clock_of(token: &str) -> Option<(i64, i64)> {
    let (digits, pm) = match (token.strip_suffix("am"), token.strip_suffix("pm")) {
        (Some(digits), _) => (digits, Some(false)),
        (_, Some(digits)) => (digits, Some(true)),
        _ => (token, None),
    };
    let (hour, minute) = match digits.split_once(':') {
        Some((hour, minute)) if minute.len() == 2 => (hour.parse().ok()?, minute.parse().ok()?),
        None if pm.is_some() => (digits.parse::<i64>().ok()?, 0),
        _ => return None,
    };
    let hour = match pm {
        Some(_) if !(1..=12).contains(&hour) => return None,
        Some(true) => hour % 12 + 12,
        Some(false) => hour % 12,
        None => hour,
    };
    (hour < 24 && minute < 60).then_some((hour, minute))
}

/// 1970-01-01 起的天數換成公曆的年、月、日（Howard Hinnant 的演算法）。
fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let shifted = days + 719_468;
    let era = shifted.div_euclid(146_097);
    let day_of_era = shifted - era * 146_097;
    let year_of_era =
        (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_index = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_index + 2) / 5 + 1;
    let month = if month_index < 10 {
        month_index + 3
    } else {
        month_index - 9
    };
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    (year, month, day)
}

/// 這台機器的時區名稱（America/Los_Angeles）：`TZ`，否則 /etc/localtime 指到的檔案。
fn local_zone() -> Option<&'static str> {
    static ZONE: OnceLock<Option<String>> = OnceLock::new();
    ZONE.get_or_init(|| {
        let named = |path: &str| {
            path.rsplit_once("zoneinfo/")
                .map(|(_, name)| name.to_string())
        };
        if let Ok(zone) = std::env::var("TZ") {
            let zone = zone.trim_start_matches(':');
            return named(zone).or_else(|| {
                (zone.contains('/') && !zone.starts_with('/')).then(|| zone.to_string())
            });
        }
        std::fs::read_link("/etc/localtime")
            .ok()
            .and_then(|path| named(&path.to_string_lossy()))
            .or_else(|| {
                std::fs::read_to_string("/etc/timezone")
                    .ok()
                    .map(|text| text.trim().to_string())
                    .filter(|text| !text.is_empty())
            })
    })
    .as_deref()
}

#[cfg(test)]
mod tests {
    use super::*;

    const LA: &str = "America/Los_Angeles";
    /// 夏令時間的洛杉磯（UTC−7）。
    fn pdt(_: i64) -> i64 {
        -7 * 3_600
    }
    /// 2026-08-12T04:15:42Z，洛杉磯是 8/11 21:15。
    const AT: u64 = 1_786_508_142_000;

    fn hit(text: &str) -> Option<Hit> {
        parse_with(text, AT, Some(LA), &pdt)
    }

    #[test]
    fn the_session_limit_resets_at_the_next_time_of_day() {
        let found =
            hit("You've hit your session limit · resets 10:40pm (America/Los_Angeles)").unwrap();
        assert_eq!(found.kind, "five_hour");
        // 8/11 22:40 洛杉磯 = 8/12 05:40Z
        assert_eq!(found.resets_at, Some(1_786_513_200));
        // 已經過了的時刻是明天的
        let found =
            hit("You've hit your session limit · resets 2am (America/Los_Angeles)").unwrap();
        assert_eq!(found.resets_at, Some(1_786_525_200));
    }

    #[test]
    fn a_model_of_its_own_and_a_date() {
        let found =
            hit("You've hit your Fable limit · resets Aug 14, 9am (America/Los_Angeles)").unwrap();
        assert_eq!(found.kind, "seven_day_fable");
        // 8/14 09:00 洛杉磯 = 8/14 16:00Z
        assert_eq!(found.resets_at, Some(1_786_723_200));
        let found = hit("You've hit your weekly Opus limit · resets Thu 9am (America/Los_Angeles)")
            .unwrap();
        assert_eq!(found.kind, "seven_day_opus");
        // 8/11 是星期二，下一個星期四 9am 是 8/13 16:00Z
        assert_eq!(found.resets_at, Some(1_786_636_800));
        assert_eq!(
            hit("You've hit your weekly limit · resets Aug 14 at 9am")
                .unwrap()
                .kind,
            "seven_day"
        );
    }

    #[test]
    fn spend_limits_and_budgets() {
        assert_eq!(
            hit("You've hit your individual spend limit").unwrap().kind,
            "spend_limit"
        );
        assert_eq!(
            hit("You've hit your team's shared budget · resets Sep 1")
                .unwrap()
                .kind,
            "spend_limit"
        );
    }

    #[test]
    fn what_is_not_understood_is_not_guessed() {
        // 別的時區算不出時刻，但還是知道用完了
        let found = hit("You've hit your session limit · resets 10:40pm (Europe/Berlin)").unwrap();
        assert_eq!(found.resets_at, None);
        assert_eq!(
            hit("You've hit your session limit · resets soon")
                .unwrap()
                .resets_at,
            None
        );
        assert!(hit("You've hit your something limit").is_none());
        assert!(hit("API Error: Request rejected (429) · Upstream rate limit exceeded").is_none());
    }

    #[test]
    fn dates_round_trip() {
        for days in [-1, 0, 59, 365, 20_000, 20_678] {
            let (year, month, day) = civil_from_days(days);
            assert_eq!(crate::transcript::days_from_civil(year, month, day), days);
        }
        assert_eq!(civil_from_days(20_676), (2026, 8, 11));
    }
}
