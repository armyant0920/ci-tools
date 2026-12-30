# ci-tools：共用的機密掃描

所有專案共用同一套機密掃描。腳本、規則、例外、放行人員與信件內容都放在這個專案，改一處，所有專案下一個 pipeline 就生效。

AI 複審的準則（skill）放在 Agent 上維護，不在這個專案裡，兩邊互不相依。

- **Runner 決定擋或不擋**；Agent 只做複審，停擺時維持掃描結果。
- 各專案的 `.gitlab-ci.yml` 只有一段固定的 job，呼叫 Runner 主機上的 `C:\ci-tools\secret-scan.ps1`。
- 環境：GitLab CE 10.6.3；Runner 1 台，Windows、shell executor、Windows PowerShell 5.1。

> 這一版的腳本沒有在 PowerShell 執行過。派送時會先做語法檢查，有錯就不會切換版本；第一次導入請照「佈署步驟」在測試分支驗證。

## 1. 檔案

| 位置 | 用途 | 來源 |
|---|---|---|
| `.gitlab-ci.yml` | ci-tools 自己的 pipeline：檢查、派送 | 新增 |
| `Deploy-CiTools.ps1` | 檢查檔案、複製到 Runner 主機、切換版本、通知主管 | 新增 |
| `launcher\secret-scan.ps1` | 各專案唯一呼叫的檔案；讀 `current.txt` 後執行使用中版本 | 新增 |
| `secret-scan\Run-SecretScan.ps1` | 入口腳本：原本寫在各專案 yml 裡的六個步驟 | 新增 |
| `secret-scan\Common.ps1` | 寄信、webhook、信件範本的共用函式 | 新增 |
| `secret-scan\mail-templates.json` | 所有信件與 webhook 的中文文字 | 新增 |
| `secret-scan\projects\_default.json` | 專案設定的預設值與各項目說明 | 新增 |
| `secret-scan\projects\ERP_MVC.json` | ERP_MVC 的設定（額外排除路徑、放行人員） | 新增 |
| `secret-scan\Check-GuardFiles.ps1` | 防護檔異動偵測，改成只看專案的 `.gitlab-ci.yml` | 修改 |
| `secret-scan\Invoke-AiReview.ps1` | AI 複審，新增 skill 模式與版本檢查 | 修改 |
| `secret-scan\Test-AiReview.ps1` | Agent 連線測試，同樣支援 skill 模式 | 修改 |
| `secret-scan\secret-review-prompt.txt` | 不用 skill 時送給 AI 的準則 | 沿用，未修改 |
| `secret-scan\Scan-Secrets.ps1` | 掃描主程式 | **從 ERP_MVC 的 `ci\` 複製，不用改** |
| `secret-scan\Resolve-Override.ps1` | 核准人放行 | **從 ERP_MVC 的 `ci\` 複製，不用改** |
| `secret-scan\secret-scan-rules.json` | 規則（2026-11-19 版，已拿掉專案專屬的排除路徑） | 沿用，只改 `exclude` |
| `project-job\secret_scan-job.yml` | 貼進各專案 `.gitlab-ci.yml` 的固定 job | 新增 |

Runner 主機上派送後的樣子：

```
C:\ci-tools\
  secret-scan.ps1                    launcher
  current.txt                        使用中版本的資料夾名稱
  versions\
    20261120-153000-ab12cd34\        每次派送一個資料夾，保留最近 5 個
      version.txt
      secret-scan\ ...
```

## 2. 佈署步驟

### A. 準備

1. **Runner 主機**：建立 `C:\ci-tools`，讓執行 gitlab-runner 服務的 Windows 帳號有「修改」權限。要用別的位置，就在 ci-tools 專案設變數 `CI_TOOLS_ROOT`，並同步修改各專案 job 裡的路徑。
2. **GitLab 建立專案 `ci-tools`**（Private）。
   - 成員只加維護者。能 push 這個專案的人，就改得到所有專案的規則與放行人員。
   - Settings → CI/CD → Runners：啟用同一台 Runner。
   - 確認這個專案拿得到 `SMTP_SERVER`、`SMTP_PORT`、`SENDER_EMAIL`、`MANAGER_EMAIL`（`NOTIFY_WEBHOOK` 選用）。如果這些是設在專案層級，要在 ci-tools 再設一次。
3. **放入檔案**：把這包檔案放進 repo（`.gitlab-ci.yml` 要在 repo 最上層），再複製兩個檔案到 `secret-scan\`：`Scan-Secrets.ps1`、`Resolve-Override.ps1`，不用改。
   - 要用目前 Runner 在跑的那一版：`Scan-Secrets.ps1` 裡找得到 `WholeFiles` 才對。拿到舊版時，派送前的檢查會指出缺少哪個參數。
   - `secret-scan-rules.json` 已經附在這包裡。原本 `exclude` 的 ERP_MVC 專屬路徑搬到 `projects\ERP_MVC.json`，`ci/*.ps1` 已拿掉。
4. **填 `secret-scan\projects\ERP_MVC.json` 的 `approvers`**：把 GitLab 變數 `SCAN_APPROVERS` 的帳號搬過來。先留空也可以，會沿用變數。
5. **Agent**：確認 CICD 程式底下已經建立 skill `secret-review`。它的內容只在 Agent 上維護。

### B. 派送 ci-tools

6. **第一次直接 push 到 master**。`deploy` job 會先檢查，預期 log 出現 `[deploy] checks passed: ...`；有問題會逐項列出檔名與行號，而且不會派送，照著修再 push。這時還沒有專案在用，派送了也不影響任何人。
7. **檢查通過後會接著派送**，預期 log：`[deploy] now in use: <版本> (before: none) under C:\ci-tools`，主管會收到「ci-tools 已派送新版本」。之後的修改才需要先 push 到其他分支（只跑 `validate`），確認後再合併到 master。
8. **到 Runner 主機確認**：`C:\ci-tools\secret-scan.ps1`、`current.txt`、`versions\<版本>\secret-scan\` 都在。

### C. 在 ERP_MVC 的測試分支驗證

9. **從 develop 開分支**（例如 `ci-tools-test`），做兩件事後 push：
   - `.gitlab-ci.yml`：把整個 `secret_scan` job（含上方的註解區塊，到「測試區 (develop branch)」的分隔線之前）換成 `project-job\secret_scan-job.yml` 的內容。其他 job 與 `before_script` 不動。
   - 刪除 repo 裡的 `ci\` 資料夾。
10. **看 `secret_scan` 的 log**，預期依序出現：

    ```
    [run] ci-tools <版本>; project settings: ERP_MVC.json; approvers from: ...
    [run] 3 project exclude(s) added to the shared rules.
    [guard] 'ci-tools-test' is not a watched branch; skipped.
    [secret-scan] diff mode: ... changed file(s) since ...; checking whole files.
    OK: secret scan passed.
    ```
11. **在測試分支跑過這幾種情況**：

    | 做法 | 預期 |
    |---|---|
    | 加一行寫死的假密碼後 push | job 失敗，推送者收到「機密掃描未通過」 |
    | 核准人對失敗的 job 按 Retry | log 出現 `released by an approver`，主管收到放行通知 |
    | 移除那一行後 push | 通過，log 出現 `recorded ... as the last passed commit` |
    | 加一行 `"\\fs1\share\..."` 後 push | 通過，推送者收到「代碼品質警告」 |
    | 把測試分支加進 `ERP_MVC.json` 的 `guard_branches`，再改一次 yml | 主管收到「掃描防護設定有異動」（測完記得拿掉） |

### D. 切換

12. **測試分支合併回 develop**。develop 第一次跑新流程時，主管會收到一封「掃描防護設定有異動」，列出 `ci/...` 與放行名單 removed、`.gitlab-ci.yml` changed，屬於預期，只會出現一次。master 與 Tag 第一次也各有一封。
13. **master、Tag 隨平常的合併與上版帶入**。還沒合併 develop 的分支繼續用舊流程（repo 內的 `ci\`），兩種流程可以並存，「上次通過的 commit」紀錄共用，不會歸零。

### E. 改用 Agent 上的 skill（步驟 D 穩定後再做）

預設 `ai_skill` 是空白，AI 複審與集中化之前完全相同（每次送出 `secret-review-prompt.txt`）。

14. **在 Runner 主機測試 skill 模式**：

    ```powershell
    $env:ERP_AGENT_API_KEY = "..."
    powershell -ExecutionPolicy Bypass -File C:\ci-tools\versions\<版本>\secret-scan\Test-AiReview.ps1 -SkillName secret-review
    ```

    預期：`skill: name=secret-review version=<skill 內文寫的版本> (stated by the model)`，判定是 id=1 `false_positive`、id=2 `secret`，最後一行 `OK`。
15. **通過後**，把 `secret-scan\projects\_default.json` 改成 `"ai_skill": "secret-review"`，`ai_skill_version` 維持空白，push 到 master。
16. **之後 log 會多一行** `[ai-review] skill=secret-review version=<版本> ...`，被擋下與放行的信件也會列出準則名稱與版本。

### F. 收尾

17. `approvers` 填進 json 並派送後，刪除 ERP_MVC 的 GitLab 變數 `SCAN_APPROVERS`。`SCAN_MAIN_BRANCHES`、`SCAN_GUARD_BRANCHES` 已由設定檔取代，也可以刪除。
18. 其他專案導入見第 5 節。

## 3. 退回

| 情況 | 做法 |
|---|---|
| 新派送的 ci-tools 有問題 | 把 Runner 主機 `C:\ci-tools\current.txt` 的內容改成上一版的資料夾名稱（主管的派送通知信裡有寫），下一個 job 立刻生效 |
| 整個新流程要退回 | 在 ERP_MVC revert 步驟 9 的 commit，yml 的 job 與 `ci\` 都會回來 |
| skill 模式有問題 | 把 `ai_skill` 改回空白並派送 |

## 4. 日常維護

規則、設定與信件文字都是改這個專案：分支上先跑 `validate`，合併到 master 後自動派送，主管會收到異動檔案清單。複審準則（skill）則是在 Agent 上改，與這個專案無關。

- **規則**：改 `secret-scan\secret-scan-rules.json`。新規則先用不在 `block_severity` 裡的等級（例如 Medium）試跑，只警告不擋；確認沒問題再調成 High。規則運算式寫錯時，派送前就會被擋下。
- **專案的例外、分支、放行人員、收件者**：改 `secret-scan\projects\<專案>.json`，各項目說明在 `_default.json`。
- **信件文字**：改 `secret-scan\mail-templates.json`。
- **複審準則（skill）**：直接在 Agent 的技能編輯畫面修改，並把內文的版本往上加。不用改 ci-tools，下一次呼叫就生效。
  - 每次 AI 複審用的 skill 名稱與版本會寫在 job log，被擋下與放行的信件也會列出，事後查得到是哪一版判的。
  - 改完用 `Test-AiReview.ps1 -SkillName secret-review` 測一次。
  - `_default.json` 的 `ai_skill_version` 請維持空白。填了就會要求 Agent 上的版本與它相同，等於把兩邊綁在一起。

## 5. 其他專案導入

1. `.gitlab-ci.yml`：`stages` 加上 `check`（排在 deploy 之前），貼上 `project-job\secret_scan-job.yml`。
2. 專案的 Secret Variables：`ERP_AGENT_API_KEY`（每個系統各一把；沒設定時 AI 複審自動停用），需要時加 `ERP_AGENT_SYSTEM_CODE`、`ERP_AGENT_PROGRAM_CODE`。寄信用的 `SMTP_SERVER` 等變數要拿得到。
3. 需要額外排除路徑、放行人員或不同收件者時，在 `secret-scan\projects\` 新增 `<專案>.json`；不需要就不用加，會套用 `_default.json`。
4. 收件者：`mail_project` 留空時用變數 `ERP_EMAIL`。其他系統的專案請在 json 填 `mail_project`。

## 6. 已知限制

- **共用資料夾可被改寫**：Runner 上所有專案的 job 都用同一個 Windows 帳號執行，任一專案的 yml 都寫得進 `C:\ci-tools\`，而且不會觸發通知。這是已接受的風險，與狀態資料夾相同。要更嚴，就改成對 Runner 帳號唯讀、由另一個帳號派送。
- **skill 的名稱與版本目前由模型照抄 skill 內文**，不是 Agent 服務保證的。Agent 之後若在回應最外層提供 `skill.name`、`skill.version`，腳本會優先採用。
- 請求裡不會提到預期的 skill 名稱，所以回覆說得出名稱與版本，代表 skill 內文確實有載入。
- 其餘限制（只檢查一次 push 的最終內容、狀態記在 Runner 主機等）與集中化之前相同。