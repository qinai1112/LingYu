"""Exercise real refresh merging and next-open routing without credentials or network."""
from pathlib import Path
import tempfile, subprocess

quota = Path('boringNotch/managers/AiQuotaManager.swift').read_text()
routing = Path('boringNotch/BoringViewCoordinator.swift').read_text()
code = 'import Foundation\n'
code += quota[quota.index('struct AiQuotaWindow:'):quota.index('    var provider: AiQuotaProviderId?', quota.index('struct AiQuotaSnapshotItem:'))]
code += '''
}
class Store {
    var snapshots = [AiQuotaSnapshotItem]()
    var visibleSnapshots: [AiQuotaSnapshotItem] { snapshots }
    var retried = false
    func retryIncompleteRefresh() { retried = true }
    func stripCredentials(_ item: AiQuotaSnapshotItem) -> AiQuotaSnapshotItem { item }
    func persistRefreshedCredentialsIfNeeded(_ items: [AiQuotaSnapshotItem]) {}
    struct AccountRecord { let id: String; let label: String }
    var customAccounts: [String: [AccountRecord]] = ["antigravity": [
        AccountRecord(id: "a", label: "主力号"),
        AccountRecord(id: "b", label: "b@example.com"),
        AccountRecord(id: "c", label: "c@example.com")
    ]]
    func accounts(for providerId: String) -> [AccountRecord] { customAccounts[providerId] ?? [] }
'''
code += quota[quota.index('    private func mergeQuota'):quota.index('    func refreshNow')].replace('private func mergeQuota','func mergeQuota')
code += '''
}
let store = Store()
func sample(_ id: String, _ provider: String = "antigravity") -> AiQuotaSnapshotItem {
    AiQuotaSnapshotItem(providerId: provider, accountId: id, accountLabel: id, available:true,
        isBalanceBased:false, primary:AiQuotaWindow(label:"5小时", remainingPercent:43, resetEpoch:nil, resetText:nil),
        secondary:provider == "antigravity" ? AiQuotaWindow(label:"7天",remainingPercent:21,resetEpoch:nil,resetText:nil) : nil,
        balanceAmount:nil,balanceCurrency:nil,balanceTotalReference:nil,planLabel:nil,statusMessage:nil,
        updatedEpoch:Date().timeIntervalSince1970,updatedCredentialsJSON:nil)
}
let providers:Set<String> = ["antigravity","copilot"]
let initial = [sample("a"),sample("b"),sample("c"),sample("d","copilot")]
store.mergeQuota(initial, providers:providers)
precondition(!store.retried && store.snapshots.count == 4)
var a = initial[0], b = initial[1]
a.secondary = nil
b.available = false
store.mergeQuota([a,b],providers:providers)
precondition(store.retried && store.snapshots.count == 4)
precondition(store.snapshots[0].secondary?.remainingPercent == 21)
precondition(store.snapshots[1].available && store.snapshots[2].available && store.snapshots[3].secondary == nil)
store.mergeQuota(initial,providers:providers)
precondition(store.snapshots.allSatisfy { $0.cachedSince == nil })
precondition(store.snapshots.first(where: { $0.accountId == "a" })?.accountLabel == "主力号")
let ghostLocal = sample("local:a@example.com")
let ghostBareLocal = sample("local")
let ghostOrphan = sample("orphan-uuid")
store.snapshots.append(contentsOf: [ghostLocal, ghostBareLocal, ghostOrphan, sample("a")])
store.mergeQuota([ghostLocal, ghostBareLocal, ghostOrphan], providers:providers)
precondition(store.snapshots.filter { $0.providerId == "antigravity" }.count == 3)
precondition(Set(store.snapshots.filter { $0.providerId == "antigravity" }.compactMap(\.accountId)) == ["a", "b", "c"])
store.snapshots.removeFirst()
store.mergeQuota([a],providers:["copilot"])
precondition(store.snapshots.count == 3)
enum NotchViews { case home, screenshots, transfer, converter }
enum Key { case captureTabSubMode }
enum Defaults { static var mode = ""; static subscript(_ key:Key) -> String { get { mode } set { mode = newValue } } }
class Route {
    var currentView = NotchViews.home
    var smartResultPage = true
'''
code += routing[routing.index('    private var pendingResult:'):routing.index('    @Default(.hudReplacement)')]
code += '''
}
let route = Route()
route.resultReady(.transfer)
route.resultReady(.screenshots,mode:"recording")
route.consumeResultPage(explicit:false)
precondition(route.currentView == .screenshots && Defaults.mode == "recording")
route.currentView = .home
route.consumeResultPage(explicit:false)
precondition(route.currentView == .home)
route.resultReady(.converter)
route.consumeResultPage(explicit:true)
route.consumeResultPage(explicit:false)
precondition(route.currentView == .home)
print("PASS quota partial, failure, late reply, recovery, ring labels, route precedence and consumption")
'''
with tempfile.TemporaryDirectory() as d:
    source = Path(d)/'test.swift'
    source.write_text(code)
    subprocess.run(['swift',str(source)],check=True)
