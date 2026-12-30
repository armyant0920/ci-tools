CI 預掃（push 前自己先跑一次 CI 檢查）
========================================

用途
----
push 到 GitLab 之前，在自己電腦上跑一次和 CI 相同的檢查，先知道會不會被擋、卡在哪一關、觸犯哪一條規則。
檢查內容與順序和 CI job（Run-SecretScan.ps1 的步驟 2、3、3b、3c）相同，直接使用 ci-tools 的掃描程式與規則檔：

  ① 機密規則        Scan-Secrets.ps1 + secret-scan-rules.json（加上專案設定的排除路徑）
  ② 機密 AI 複審    Invoke-AiReview.ps1，ERP_DEV／CICD，只能清除「確定是誤判」的命中
  ③ 品質規則        Scan-Secrets.ps1 + quality-rules.json（新站台規則只用在新站台專案）
  ④ 品質 AI 確認    Invoke-AiReview.ps1 + quality-review-prompt.txt；和 CI 一樣，機密規則通過才會送
  ⑤ AI 規範檢查     Invoke-AiCodeCheck.ps1 + ai-check-rules.json；勾選才跑，預設不跑（見下方「⑤ AI 規範檢查」）

①～④ 跟著專案設定走（projects\<專案>.json）：quality_scan 關閉、或目前分支不在 quality_scan_branches 內時，
③④ 不跑，和 CI 相同。不知道分支時（上傳檔案、不是 git 專案）無法比對分支清單，③ 照跑。

不包含：防護檔通知、核准人放行、寄信、通過紀錄、git 掃描（GITLAB／CODE_REVIEW）。
git 掃描要從 GitLab 讀已 push 的 commit，push 前讀不到；它本來也不擋 CI。


資料夾內容
----------
ci-prescan\
├─ PreScan.cmd              同仁點兩下啟動
├─ prescan-settings.json    共用設定：規則來源、Agent 金鑰、連接埠
├─ README.txt               本檔
├─ app\
│  ├─ Start-PreScan.ps1     本機網頁（只聽 127.0.0.1）
│  ├─ Run-PreScan.ps1       一次預掃：準備檔案、依序呼叫 ci-tools 的腳本、整理結果
│  ├─ PreScanCommon.ps1     共用函式
│  ├─ Fix-PreScan.ps1       產生修正版：把一個檔案的問題交給 AI 修正
│  ├─ fix-prompt.txt        修正準則（各規則怎麼改），送給 AI
│  └─ index.html            操作畫面
└─ ci-tools-copy\           Runner 共用連不到時用的 ci-tools 副本（放 secret-scan 資料夾）


管理者設定（一次）
------------------
1. 把整個 ci-prescan 資料夾放到共用資料夾，權限只給內部同仁（設定檔裡有金鑰）。
2. 規則來源（二選一，可以都設，依序嘗試）：
   a. 建議：Runner 主機把 C:\ci-tools 開唯讀共用，在 prescan-settings.json 的 tools_sources 最前面加上
      "\\\\<Runner主機>\\ci-tools"。預掃會讀 current.txt，用 CI 正在使用的那一版，ci-tools 派送新版後自動跟上。
   b. 副本：把 ci-tools 的 secret-scan 資料夾整個複製到 ci-tools-copy\ 底下。ci-tools 更新後要重新複製。
      （在 ci-tools 專案執行 Sync-PreScan.cmd <共用資料夾> 會一次更新 app\、PreScan.cmd、README.txt 與這個副本。）
   在 ci-tools 專案裡直接執行 prescan\PreScan.cmd 時，上面的來源都找不到就用專案自己的 secret-scan 資料夾，不用設定。
3. 把 ERP_DEV 的 Agent 金鑰填進 prescan-settings.json 的 agent_api_key（與 CI 的 ERP_AGENT_API_KEY 相同）。
   不填也能用：只跑規則，需要 AI 判定的命中會標「CI 會送 AI，可能被清除」。
4. 選用：prescan-settings.json 的 "ai_check": false 關閉第 ⑤ 關的勾選；"ai_check_max_lines" 調整行數上限（0＝不限）。
   兩項都沒寫時＝可以勾選、上限 20000 行。範本見 prescan-settings.template.json。
5. 選用：AI 修正建議的開關與上限："fix"（false＝關閉）、"fix_program"、"fix_items_per_call"、"fix_max_items"、
   "fix_max_minutes"。都沒寫＝開啟、CODEQC、每次 6 筆、最多 40 筆、15 分鐘。


⑤ AI 規範檢查（勾選才跑）
--------------------------
①～④ 只看固定規則命中的那幾行；⑤ 是把範圍內的程式檔整個交給 AI 依規範檢查（ai-check-prompt.txt）。
- 預設不勾：頁面每次開啟都是未勾選，要跑的人自己勾。不勾時只跑 ①～④。
- 慢：實測約每一萬行 6 分鐘；時限寫在 ai-check-rules.json（max_minutes），時間到還沒檢查的部分列為「沒檢查到」。
  範圍內的程式檔超過 ai_check_max_lines 行（預設 20000）時不執行，請縮小範圍。
- 不穩定：AI 的判斷每次可能略有不同；Agent 沒回應的部分不擋，會列出來。以 CI 的結果為準。
- 檔案以原文（不遮蔽）送給內部 Agent，和 CI 相同；機密規則沒通過時不送。
- 佔用 Agent：每個人跑的時候同時送出數個呼叫（ai-check-rules.json 的 parallel），和 CI 用同一個 Agent，
  多人同時跑會讓 CI 的 AI 檢查變慢。需要時在 prescan-settings.json 設 "ai_check": false，所有人都無法勾選。
- 開始後無法從頁面取消；關掉黑色視窗後，這次檢查可能仍在背景跑到結束或時限。
- 勾了就跑，不看專案與分支的開關（ai_check、ai_check_branches）；結果會標明 CI 在這個專案／分支跑不跑這一關。
  CI 不跑的地方，即使類別設為擋下，這裡也只列為警告。


AI 修正建議（產生修正版）
--------------------------
預掃完成後，結果頁的「🔧 AI 修正建議（單檔）」列出有問題的檔案，按「產生修正版」就把這個檔案的問題交給 AI 修正。
- 範圍：預設只修會擋下的項目；勾「連警告一起修」才含警告（只有警告的檔案預設勾選）。一次最多 fix_max_items 筆。
- 怎麼送：依問題所在位置切成幾段，每段帶前後幾行與類別宣告，連同修正準則（app\fix-prompt.txt）送給 Agent。
  AI 只回傳「第幾行到第幾行改成什麼」，由預掃程式套回原檔；超出該段範圍、重疊、寫回 __MASKED__、加略過註解的修改不採用。
- 機密：機密規則命中的那幾行以遮蔽後的內容（__MASKED__）送出；無法安全遮蔽的行不送。其他程式以原文送給內部 Agent。
- 結果：改了哪些地方（修改前後對照）、沒處理的項目與原因、需要人工處理的事（例如要加到 Web.config 的鍵名），
  以及用相同固定規則重掃修正後檔案的結果（不送 AI）。可以「複製修正後的檔案」「下載」（保留原檔的編碼），或「複製修改說明」。
- 不會改動你的專案，也沒有編譯過：請放進自己的專案建置、測試後再 commit。
- 修正準則要調整時改 app\fix-prompt.txt（UTF-8）。CommonTool、Controller 裡的 SQL 等需要改其他檔案或寫法未定的，準則要求 AI 不改、列為未處理。
- 每段約 1～3 分鐘，和 CI 用同一個 Agent；Agent 太忙時可在 prescan-settings.json 設 "fix": false。


同仁使用
--------
1. 點兩下共用資料夾裡的 PreScan.cmd。會開一個黑色視窗和瀏覽器頁面（http://127.0.0.1:8765/），用完關掉黑色視窗即可。
2. 選檔案來源：
   - 這次 push 會帶上去的檔案（建議）：填或選擇 repo 資料夾，自動找出「比對起點」之後新增、修改的檔案，
     含還沒 commit 的修改和還沒加入版控的新檔案。比對起點：分支已 push 過＝origin 上的同名分支；
     新分支＝最接近的遠端分支（和 CI 第一次 push 的判斷方式相同）。建議先 git fetch。
   - 指定檔案或資料夾：用「選擇檔案…」「選擇資料夾…」挑選（會跳出 Windows 的選擇視窗），或貼上完整路徑，
     一行一個，有沒有雙引號都可以。專案由路徑自動判斷，清單裡的路徑要在同一個 git 專案內。
   - 上傳檔案：路徑要和 repo 裡一樣（從 repo 根目錄算起），部分規則依路徑判斷；請一併填專案名稱。
3. 專案通常自動判斷（git 的 origin），上傳時請自己填。
4. 按「開始預掃」。結果會列出：會不會被擋、卡在哪一關、每一筆的檔案、行號、規則、說明、AI 判定、程式片段，
   以及不擋的警告。有裝 VS Code 的話可以點「VS Code」直接開到那一行。


和 CI 的差異
------------
- 預掃檢查工作目錄目前的內容；CI 檢查 push 上去的 commit。
- CI 的比對起點是這個分支上次「通過」檢查的 commit（記在 Runner 主機）。之前 push 被擋過、還沒通過的話，
  CI 的範圍會比預掃估計的大；這時可以在「進階」指定比對起點（例如 origin/develop）把範圍放大。
- 預掃不做 git blame，結果不標示寫下該行的人。
- AI 的判斷每次可能略有不同；以 CI 的結果為準。


常見問題
--------
- 一閃就關、或出現「無法載入，因為這個系統上已停用指令碼執行」：開發機的 PowerShell 原則比 RemoteSigned 更嚴，請洽管理者。
- 頁面寫「找不到 ci-tools」：tools_sources 的路徑連不到，或副本資料夾裡沒有 Scan-Secrets.ps1。
- 「這個資料夾不是 git 專案」：電腦沒有安裝 git，或填的資料夾不在 repo 裡。
- 工作資料（複製的檔案、紀錄）放在 %LOCALAPPDATA%\ci-prescan\jobs，超過一天的下次啟動時自動刪除。
