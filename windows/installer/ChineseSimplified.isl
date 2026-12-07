; 简体中文安装向导语言包 (Inno Setup 6 Unicode)
[LangOptions]
LanguageName=简体中文
LanguageID=$0804
LanguageCodePage=0
DialogFontName=Microsoft YaHei UI
DialogFontSize=9
WelcomeFontName=Microsoft YaHei UI
WelcomeFontSize=12
TitleFontName=Microsoft YaHei UI
TitleFontSize=24
CopyrightFontName=Microsoft YaHei UI
CopyrightFontSize=9

[Messages]
SetupAppTitle=安装向导
SetupWindowTitle=安装 — %1
UninstallAppTitle=卸载程序
UninstallAppFullTitle=卸载 %1

InformationTitle=提示信息
ConfirmTitle=确认
ErrorTitle=错误

SetupLdrStartupMessage=即将安装 %1，是否继续？
LdrCannotCreateTemp=无法创建临时文件，安装已中止。
LdrCannotExecTemp=无法在临时目录中执行文件，安装已中止。

LastErrorMessage=%1。%n%n错误 %2：%3
SetupFileMissing=安装目录中缺少文件 %1，请重新下载安装包。
SetupFileCorrupt=安装包文件已损坏，请重新下载一份新的安装包。
SetupFileCorruptOrWrongVer=安装包文件已损坏或版本不兼容，请重新下载。
InvalidParameter=命令行参数无效：%n%n%1
SetupAlreadyRunning=安装程序已在运行中。
WindowsVersionNotSupported=此程序不支持当前版本的 Windows。
WindowsServicePackRequired=此程序需要 %1 Service Pack %2 或更高版本。
NotOnThisPlatform=此程序无法在 %1 上运行。
OnlyOnThisPlatform=此程序必须在 %1 上运行。
OnlyOnTheseArchitectures=此程序仅支持以下处理器架构的 Windows：%n%n%1
WinVersionTooLowError=此程序需要 %1 版本 %2 或更高版本。
WinVersionTooHighError=此程序无法安装在 %1 版本 %2 或更高版本上。

AdminPrivilegesRequired=安装此程序需要管理员权限。
PowerUserPrivilegesRequired=安装此程序需要管理员或 Power Users 权限。
SetupAppRunningError=检测到 %1 正在运行。%n%n请先关闭它，然后点击「确定」继续，或点击「取消」退出安装。
UninstallAppRunningError=检测到 %1 正在运行。%n%n请先关闭它，然后点击「确定」继续，或点击「取消」退出卸载。

ErrorCreatingDir=安装程序无法创建目录「%1」
ErrorTooManyFilesInDir=无法在目录「%1」中创建文件，文件数量过多。

ExitSetupTitle=退出安装
ExitSetupMessage=安装尚未完成。如果现在退出，将不会安装此程序。%n%n您之后可以随时再次运行安装程序。%n%n确定要退出安装吗？
AboutSetupMenuItem=关于安装程序(&A)...
AboutSetupTitle=关于安装程序
AboutSetupMessage=%1 版本 %2%n%3%n%n%1 主页：%n%4
AboutSetupNote=
TranslatorNote=

ButtonBack=< 上一步(&B)
ButtonNext=下一步(&N) >
ButtonInstall=立即安装(&I)
ButtonOK=确定
ButtonCancel=取消
ButtonYes=是(&Y)
ButtonYesToAll=全部为是(&A)
ButtonNo=否(&N)
ButtonNoToAll=全部为否(&O)
ButtonFinish=完成(&F)
ButtonBrowse=浏览(&R)...
ButtonWizardBrowse=浏览(&R)...
ButtonNewFolder=新建文件夹(&M)

SelectLanguageTitle=选择安装语言
SelectLanguageLabel=请选择安装过程中使用的语言：

ClickNext=请点击「下一步」继续，或点击「取消」退出安装程序。
BeveledLabel=灵屿 LingYu
BrowseDialogTitle=选择文件夹
BrowseDialogLabel=请在下方列表中选择一个文件夹，然后点击「确定」。
NewFolderName=新建文件夹

WelcomeLabel1=欢迎使用 [name] 安装向导
WelcomeLabel2=本向导将在您的电脑上安装 [name/ver]。%n%n建议您在继续之前先关闭正在运行的旧版程序。

WizardLicense=许可协议
LicenseLabel=继续安装前，请阅读以下重要信息。
LicenseLabel3=请仔细阅读以下许可协议，您必须接受协议条款后才能继续安装。
LicenseAccepted=我同意此协议(&A)
LicenseNotAccepted=我不同意此协议(&D)

WizardInfoBefore=重要说明
InfoBeforeLabel=继续安装前，请阅读以下重要信息。
InfoBeforeClickLabel=准备好继续安装时，请点击「下一步」。

WizardInfoAfter=安装说明
InfoAfterLabel=继续之前，请阅读以下重要信息。
InfoAfterClickLabel=准备好继续时，请点击「下一步」。

WizardSelectDir=选择安装位置
SelectDirDesc=您希望将 [name] 安装到哪里？
SelectDirLabel3=安装程序将把 [name] 安装到以下文件夹。
SelectDirBrowseLabel=点击「下一步」继续；如需更改安装文件夹，请点击「浏览」。
DiskSpaceGBLabel=至少需要 [gb] GB 可用磁盘空间。
DiskSpaceMBLabel=至少需要 [mb] MB 可用磁盘空间。
CannotInstallToNetworkDrive=无法安装到网络驱动器。
CannotInstallToUNCPath=无法安装到 UNC 网络路径。
InvalidPath=请输入包含盘符的完整路径，例如：%n%nC:\APP
InvalidDrive=您选择的驱动器或共享路径不存在或无法访问，请重新选择。
DiskSpaceWarningTitle=磁盘空间不足
DiskSpaceWarning=安装至少需要 %1 KB 可用空间，但所选驱动器仅剩 %2 KB。%n%n确定要继续安装吗？
DirNameTooLong=文件夹名称或路径过长。
InvalidDirName=文件夹名称无效。
BadDirName32=文件夹名称不能包含以下任意字符：%n%n%1
DirExistsTitle=文件夹已存在
DirExists=文件夹：%n%n%1%n%n已存在。是否仍安装到此文件夹（覆盖升级推荐点「是」）？
DirDoesntExistTitle=文件夹不存在
DirDoesntExist=文件夹：%n%n%1%n%n不存在。是否创建该文件夹？

WizardSelectComponents=选择组件
SelectComponentsDesc=请选择需要安装的组件。
SelectComponentsLabel2=勾选您想要安装的组件，取消勾选不需要的组件，准备好后点击「下一步」。
FullInstallation=完整安装
CompactInstallation=精简安装
CustomInstallation=自定义安装
NoUninstallWarningTitle=组件已存在
NoUninstallWarning=检测到以下组件已安装在您的电脑上：%n%n%1%n%n取消勾选不会将其卸载。确定继续吗？
ComponentSize1=%1 KB
ComponentSize2=%1 MB
ComponentsDiskSpaceGBLabel=当前选择至少需要 [gb] GB 磁盘空间。
ComponentsDiskSpaceMBLabel=当前选择至少需要 [mb] MB 磁盘空间。

WizardSelectTasks=选择附加任务
SelectTasksDesc=您希望执行哪些附加操作？
SelectTasksLabel2=请选择在安装 [name] 时需要执行的附加任务，然后点击「下一步」。

WizardSelectProgramGroup=选择开始菜单文件夹
SelectStartMenuFolderDesc=快捷方式应创建在哪里？
SelectStartMenuFolderLabel3=安装程序将在以下开始菜单文件夹中创建程序快捷方式。
SelectStartMenuFolderBrowseLabel=点击「下一步」继续；如需更改文件夹，请点击「浏览」。
NoIconsCheck=不创建开始菜单文件夹(&D)
MustEnterGroupName=请输入文件夹名称。
GroupNameTooLong=文件夹名称或路径过长。
InvalidGroupName=文件夹名称无效。
BadGroupName=文件夹名称不能包含以下任意字符：%n%n%1
NoProgramGroupCheck2=不创建开始菜单文件夹(&D)

WizardReady=准备安装
ReadyLabel1=安装程序已准备好在您的电脑上安装 [name]。
ReadyLabel2a=点击「立即安装」开始安装，或点击「上一步」检查和修改设置。
ReadyLabel2b=点击「立即安装」开始安装。
ReadyMemoUserInfo=用户信息：
ReadyMemoDir=安装目录：
ReadyMemoType=安装类型：
ReadyMemoComponents=已选组件：
ReadyMemoGroup=开始菜单文件夹：
ReadyMemoTasks=附加任务：

WizardPreparing=正在准备安装
PreparingDesc=正在准备在您的电脑上安装 [name]。
PreviousInstallNotCompleted=之前的安装或卸载尚未完成，请重启电脑后再继续。
CannotContinue=安装无法继续，请点击「取消」退出。
ApplicationsFound=以下程序正在使用需要更新的文件，建议允许安装程序自动关闭它们。
ApplicationsFound2=以下程序正在使用需要更新的文件，建议允许安装程序自动关闭它们，安装完成后会自动重新启动。
CloseApplications=自动关闭这些程序(&A)
DontCloseApplications=不关闭这些程序(&D)
ErrorCloseApplications=安装程序无法自动关闭全部相关程序，建议先手动关闭后再继续。
PrepareToInstallNeedsRestart=安装程序需要重启电脑。是否立即重启？

WizardInstalling=正在安装
InstallingLabel=正在将 [name] 安装到您的电脑，请稍候…

FinishedHeadingLabel=[name] 安装完成
FinishedLabelNoIcons=[name] 已成功安装到您的电脑上。
FinishedLabel=[name] 已成功安装到您的电脑上，您可以通过桌面或开始菜单快捷方式随时启动。
ClickFinish=点击「完成」退出安装向导。
FinishedRestartLabel=需要重启电脑以完成 [name] 的安装。是否立即重启？
FinishedRestartMessage=需要重启电脑以完成 [name] 的安装。%n%n是否立即重启？
ShowReadmeCheck=查看说明文件
YesRadio=是，立即重启电脑(&Y)
NoRadio=否，稍后手动重启(&N)
RunEntryExec=启动 %1
RunEntryShellExec=查看 %1

StatusExtractFiles=正在释放程序文件…
StatusCreateIcons=正在创建快捷方式…
StatusCreateIniEntries=正在写入配置…
StatusCreateRegistryEntries=正在写入系统启动项…
StatusRegisterFiles=正在注册组件…
StatusSavingUninstall=正在保存卸载信息…
StatusRunProgram=正在完成安装…
StatusRestartingApplications=正在重新启动程序…
StatusRollback=正在回滚更改…

UninstallStatusLabel=正在从您的电脑上卸载 %1，请稍候…
UninstalledAll=%1 已成功从您的电脑中卸载。
UninstalledMost=%1 卸载完成。%n%n部分用户数据或文件夹未能自动移除，您可以手动删除。
UninstalledAndNeedsRestart=需要重启电脑以完成 %1 的卸载。%n%n是否立即重启？
UninstallDataCorrupted=文件「%1」已损坏，无法卸载。
ConfirmUninstall=确定要彻底卸载 %1 及其全部组件吗？
UninstallNotFound=文件「%1」不存在，无法卸载。

ErrorOpeningFile=打开文件失败：
ErrorReadingFile=读取文件失败：
ErrorWritingFile=写入文件失败：
ErrorCreatingFile=创建文件失败：
ErrorCopyingFile=复制文件失败：
ErrorDeletingFile=删除文件失败：
ErrorRegisterServer=无法注册 DLL/OCX：%1
ErrorRegSvr32Failed=RegSvr32 失败，退出码 %1
ErrorRestartReplace=RestartReplace 失败：
ErrorElevationRequired=此操作需要管理员权限。
ErrorChangingAttr=修改文件属性失败：
ErrorCreatingIcon=创建快捷方式失败：
ErrorFileExists=目标文件已存在：
FileAbortRetryIgnore2=点击「重试」再试一次，「忽略」跳过此文件（不推荐），或「中止」取消安装。
FileAbortRetryIgnoreSkipNotRecommended=点击「重试」再试一次，「忽略」跳过此文件（不推荐），或「中止」取消安装。
SourceIsCorrupted=源文件已损坏
SourceDoesntExist=源文件「%1」不存在
ExistingFileReadOnly2=无法替换现有只读文件。
ExistingFileReadOnlyRetry=取消只读属性并重试
ExistingFileReadOnlyKeepExisting=保留现有文件
ErrorReadingExistingDest=读取现有文件时出错：
FileExistsSelectAction=选择操作
FileExists2=该文件已存在。
FileExistsOverwriteExisting=覆盖现有文件
FileExistsKeepExisting=保留现有文件
FileExistsOverwriteOrKeepAll=对后续冲突全部执行此操作
ExistingFileNewerSelectAction=选择操作
ExistingFileNewer2=现有文件比即将安装的文件更新。
ExistingFileNewerOverwriteExisting=覆盖现有文件
ExistingFileNewerKeepExisting=保留现有文件（推荐）
ExistingFileNewerOverwriteOrKeepAll=对后续冲突全部执行此操作
ErrorChangingAttributes=尝试修改现有文件属性时出错：
ErrorCreatingTemp=尝试在目标目录创建文件时出错：
ErrorReadingSource=尝试读取源文件时出错：
ErrorCopying=尝试复制文件时出错：
ErrorReplacingExistingFile=尝试替换现有文件时出错：
ErrorRestartReplace2=重启后替换失败：
ErrorRenamingTemp=尝试重命名目标目录中的文件时出错：
ErrorRegistering=无法注册 DLL/OCX：%1
ErrorRegisteringTypeLib=无法注册类型库：%1
ErrorLoadingFile=加载文件失败：%1
ErrorUninstalling=卸载过程中出错。
