# 拾音 NE 測試版：在別台 MacBook 上安裝

即時字幕改用 Cohere Transcribe 2（中文；英文、日文、韓文還在實驗），還會改正的灰字在 Neural Engine 上辨識，用電池時比較省電。這是從[拾音](https://github.com/juinwei7/Shiyin)改的測試版，不是官方版本。原始碼在 <https://github.com/luketou/Shiyin/tree/live-captions>，授權是 AGPL-3.0，不提供任何保證。

## 需要什麼

- Apple Silicon 的 Mac（M1 以上），macOS 26 以上。只在 M3 MacBook Air 16 GB 上測過
- 記憶體建議 16 GB
- 約 5 GB 的空間，第一次要連網下載模型：Cohere Transcribe 2 約 1.7 GB，Neural Engine 用的約 2.3 GB

## 安裝

1. 打開 DMG，把「拾音 NE 測試版」拖到「應用程式」。
2. 第一次打開時，macOS 會說無法驗證這個 app，因為它沒有經過 Apple 公證。按「完成」，到「系統設定 → 隱私權與安全性」，往下找到「強制打開」，按下去再確認一次。只有第一次要這樣做。
3. 允許麥克風。要錄線上會議的話，也允許錄製系統音訊。

引導裡的轉錄模型（約 1.7 GB）是錄完之後重新轉錄用的。用 Cohere 聽完整場時，錄完會直接用即時逐字稿，可以先略過，想重新轉錄再下載。

## 打開即時字幕

1. 「設定 → 轉錄」，確認「錄音中顯示即時逐字稿」是開的。
2. 「即時逐字稿的辨識」選「Cohere Transcribe 2」，模型會開始下載。
3. 下面寫「想更省電」那一行，按「下載」。進度在「設定 → 模型與空間」，兩個都寫「已下載」就好了。
4. 選好會議語言，開始錄音。

第一次錄音時，系統要花約半分鐘準備 Neural Engine，這段時間灰字先用 GPU，字幕不會停。沒有下載 Neural Engine 的模型也能用，只是比較耗電。

## 知道的限制

- 英文、日文、韓文還在實驗，沒有用真實的會議校對過；廣東話照舊用 macOS 內建的辨識
- 模糊或離麥克風很遠的聲音還是容易錯
- 不會自動更新，有新版要自己下載
- 資料放在 `~/Library/Application Support/Shiyin NE Beta`，跟官方版的拾音分開，不會動到原本的會議

## 自己從原始碼建置

要有 Xcode 26 以上：

```bash
git clone -b live-captions https://github.com/luketou/Shiyin.git
cd Shiyin
scripts/build-app.sh
```

這樣建出來的名稱、資料夾和官方版一樣，會用同一份資料。

## 移除

把 app 丟到垃圾桶，再刪掉上面的資料夾。會議和錄音也在裡面，要留的先匯出。
