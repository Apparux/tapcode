//! 會話的目標（各裝置共用，恢復對話時帶過去）。
//!
//! 目標：這個會話要做到什麼（一句話）與完成條件（一條一條，由你確認打勾）。Tap-Code 不自己推斷
//! 進度：條件只有你勾了才算完成，CLI 的任務清單、跑過的測試只在頁面上當輔助證據。每一輪的交付卡
//! 只列證據，不再要你逐輪驗收。

use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// 目標一句話、每一條完成條件最多幾個字；最多幾條條件。
const GOAL_TEXT: usize = 300;
const CONDITION_TEXT: usize = 200;
const CONDITIONS: usize = 12;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Review {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub goal: Option<Goal>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Goal {
    pub text: String,
    pub conditions: Vec<Condition>,
    /// 最後一次改目標或勾條件的時間（毫秒）。
    pub at: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Condition {
    pub id: String,
    pub text: String,
    pub done: bool,
    /// 勾上的時間。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
}

/// 頁面送來的目標：條件帶著原本的 id 時沿用（勾過的留著勾），新的給一個。
#[derive(Debug, Deserialize)]
pub struct GoalInput {
    pub text: String,
    #[serde(default)]
    pub conditions: Vec<ConditionInput>,
}

#[derive(Debug, Deserialize)]
pub struct ConditionInput {
    #[serde(default)]
    pub id: Option<String>,
    pub text: String,
}

fn clean(text: &str, limit: usize, what: &str) -> Result<String> {
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if text.is_empty() {
        bail!("{what}不能是空的");
    }
    if text.chars().count() > limit {
        bail!("{what}最多 {limit} 个字");
    }
    Ok(text)
}

impl Review {
    pub fn is_empty(&self) -> bool {
        self.goal.is_none()
    }

    /// 設定（或改寫）目標。條件照頁面送來的順序；沿用 id 的保留勾選狀態。
    pub fn set_goal(&mut self, input: GoalInput, at: u64) -> Result<()> {
        let text = clean(&input.text, GOAL_TEXT, "目标")?;
        if input.conditions.len() > CONDITIONS {
            bail!("完成条件最多 {CONDITIONS} 条");
        }
        let previous = self
            .goal
            .take()
            .map(|goal| goal.conditions)
            .unwrap_or_default();
        let mut conditions = Vec::new();
        for condition in input.conditions {
            let text = clean(&condition.text, CONDITION_TEXT, "完成条件")?;
            let kept = condition
                .id
                .as_deref()
                .and_then(|id| previous.iter().find(|old| old.id == id));
            conditions.push(match kept {
                Some(old) => Condition {
                    text,
                    ..old.clone()
                },
                None => Condition {
                    id: Uuid::new_v4().to_string(),
                    text,
                    done: false,
                    at: None,
                },
            });
        }
        self.goal = Some(Goal {
            text,
            conditions,
            at,
        });
        Ok(())
    }

    /// 勾上或取消一條完成條件；沒有這條時傳回 false。
    pub fn check(&mut self, id: &str, done: bool, at: u64) -> bool {
        let Some(goal) = self.goal.as_mut() else {
            return false;
        };
        let Some(condition) = goal.conditions.iter_mut().find(|item| item.id == id) else {
            return false;
        };
        condition.done = done;
        condition.at = done.then_some(at);
        goal.at = at;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input(text: &str, conditions: &[(Option<&str>, &str)]) -> GoalInput {
        GoalInput {
            text: text.into(),
            conditions: conditions
                .iter()
                .map(|(id, text)| ConditionInput {
                    id: id.map(String::from),
                    text: (*text).into(),
                })
                .collect(),
        }
    }

    #[test]
    fn goals_keep_checked_conditions_when_edited() {
        let mut review = Review::default();
        review
            .set_goal(
                input(
                    "  移动端登录\n体验可用 ",
                    &[(None, "布局正常"), (None, "测试通过")],
                ),
                1,
            )
            .unwrap();
        let goal = review.goal.clone().unwrap();
        assert_eq!(goal.text, "移动端登录 体验可用");
        let (first, second) = (&goal.conditions[0], &goal.conditions[1]);
        assert!(review.check(&first.id, true, 5));
        assert!(!review.check("missing", true, 5));
        // 改寫：第二條改字、第一條沿用（勾著）、多一條新的
        review
            .set_goal(
                input(
                    "移动端登录体验可用",
                    &[
                        (Some(&second.id), "登录相关测试通过"),
                        (Some(&first.id), "布局正常"),
                        (None, "错误提示清楚"),
                    ],
                ),
                9,
            )
            .unwrap();
        let goal = review.goal.clone().unwrap();
        assert_eq!(
            goal.conditions
                .iter()
                .map(|item| (item.text.as_str(), item.done))
                .collect::<Vec<_>>(),
            [
                ("登录相关测试通过", false),
                ("布局正常", true),
                ("错误提示清楚", false)
            ]
        );
        assert_eq!(goal.conditions[1].at, Some(5));
        assert_eq!(goal.at, 9);
        // 空的、太長的、太多條的不收
        assert!(review.set_goal(input(" ", &[]), 10).is_err());
        assert!(review
            .set_goal(
                input("目标", &[(None, &"长".repeat(CONDITION_TEXT + 1))]),
                10
            )
            .is_err());
        let many = vec![(None, "条件"); CONDITIONS + 1];
        assert!(review.set_goal(input("目标", &many), 10).is_err());
    }
}
