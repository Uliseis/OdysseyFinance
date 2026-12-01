#if DEBUG
import Foundation

// DEBUG-only screenshot affordance: launch with UITEST_PRESENT=<name> to auto-open a
// management sheet for capture, since CLI automation can't tap. Parallel to UITEST_TAB
// (initial tab), UITEST_DISABLE_AUTH=1 (skip Face ID gate), UITEST_SHOW_LOCK=1.
// Pass via simctl as SIMCTL_CHILD_UITEST_PRESENT=<name>.
//
// Names — Accounts tab: account-new, account-edit, anchor, interest. Transactions tab:
// categorize, tx-detail, tx-detail-transfer, tx-new, tx-edit, pair-partner, shared-create,
// match-income. Investments tab (pushes the first account's screen): investment-account,
// valuation (also opens Record Valuation there).
// Settings tab (pushes): connections, eb-setup, connect-bank, transfers, trading212, fund-prices, automations, claude,
// spaces, space-edit, groups, group-edit,
// connection-detail, categories, category-edit, rules, rule-edit, routes, route-edit, shared,
// shared-detail, budgets, budget-edit (the *-edit variants also auto-open the
// editor sheet inside the pushed screen).
enum UITestHooks {
    static var presentSheet: String? {
        ProcessInfo.processInfo.environment["UITEST_PRESENT"]
    }

    // Prefill the Transactions search field (UITEST_SEARCH=<query>) so the
    // search-only running-total pill can be captured.
    static var search: String? {
        ProcessInfo.processInfo.environment["UITEST_SEARCH"]
    }
}
#endif
