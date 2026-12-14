#!/usr/bin/env python3
"""Run from the repository root with Python 3 and the macOS Swift toolchain.

Use production code sections so no application launch, login, signing or
external service is required. Configurations and samples are temporary.
"""
from pathlib import Path
import subprocess
a=Path('boringNotch/managers/AiQuotaManager.swift').read_text()
vault=a[a.index('    private static let vaultAccountKey'):a.index('    // MARK: - Disk Persistence',a.index('    private static let vaultAccountKey'))]
src=r'''
import Foundation
import Security
enum Defaults {
 enum Key { case translationAIAPIKey }
 static var legacy = "fictional-translator"
 static subscript(_ k:Key)->String {legacy}
 static func reset(_ k:Key) { legacy="" }
}
struct FakeDefaults {
 static let standard = FakeDefaults()
 static var done=false
 func bool(forKey:String)->Bool {Self.done}
 func set(_ value:Bool,forKey:String){Self.done=value}
}
struct Config {let providerId:String}
struct Account {let id:String}
final class Vault {
 var items = ["disabled":Data("fictional-provider".utf8)]
 let keychainService = "mock"
 let providerConfigs=[Config(providerId:"disabled")]
 let antigravityAccounts:[Account]=[]
 func antigravityKeychainKey(_ id:String)->String {id}
 var failRead=false, failWrite=false, failVerify=false, failDelete=false
 func key(_ q:CFDictionary)->String { (q as NSDictionary)[kSecAttrAccount] as! String }
 func read(_ q:CFDictionary, _ item:inout CFTypeRef?) -> OSStatus {
  if failRead {return errSecUserCanceled}
  guard let data=items[key(q)] else {return errSecItemNotFound}
  item=data as NSData
  return errSecSuccess
 }
 func update(_ q:CFDictionary, _ attrs:CFDictionary)->OSStatus{
  if failWrite {return errSecAuthFailed}
  items[key(q)]=(attrs as NSDictionary)[kSecValueData] as? Data
  if failVerify {failRead=true}
  return errSecSuccess
 }
 func add(_ q:CFDictionary,_ dummy:Int?)->OSStatus {update(q,q)}
 func delete(_ q:CFDictionary)->OSStatus {
  if failDelete {return errSecAuthFailed}
  items.removeValue(forKey:key(q))
  return errSecSuccess
 }
''' +vault.replace('UserDefaults.standard','FakeDefaults.standard').replace('SecItemCopyMatching(', 'read(').replace('SecItemUpdate(', 'update(').replace('SecItemAdd(', 'add(').replace('SecItemDelete(', 'delete(')+r'''
}
let v=Vault()
v.failRead=true
v.finalizeVaultMigrationIfNeeded()
precondition(!FakeDefaults.done && v.items.count==1)
v.failRead=false
v.failWrite=true
v.finalizeVaultMigrationIfNeeded()
precondition(!FakeDefaults.done && v.items.count==1 && v.translationKey()==nil && !Defaults.legacy.isEmpty)
v.failWrite=false
v.failVerify=true
v.finalizeVaultMigrationIfNeeded()
precondition(!FakeDefaults.done && v.items["disabled"] != nil)
v.failVerify=false
v.failRead=false
v.failDelete=true
v.finalizeVaultMigrationIfNeeded()
precondition(!FakeDefaults.done && v.items["disabled"] != nil)
v.failDelete=false
v.finalizeVaultMigrationIfNeeded()
precondition(FakeDefaults.done && v.items["disabled"] == nil)
precondition(v.translationKey()=="fictional-translator" && Defaults.legacy.isEmpty)
let restart=Vault()
restart.items=v.items
precondition(restart.translationKey()=="fictional-translator")
let data=restart.items.values.first!
precondition((try! JSONDecoder().decode([String:String].self,from:data))["disabled"]=="fictional-provider")
print("mock vault: deny read, write, verification, deletion, retry, disabled account, restart passed")
'''
assert 'SecItem' not in src.replace("errSecItemNotFound","") and 'UserDefaults.standard' not in src
subprocess.run(['swift','-'],input=src,text=True,check=True)
