// 對話搜尋的簡繁對照（tap.search.setFolding）：繁體字對到簡體字，取自轉換用的 OpenCC 字典
// （STCharacters），與輸入卡的轉換共用同一個 chunk。只收一個字對一個字、長度一樣的，搜尋時位置
// 才對得回原文；一個繁體字對到好幾個簡體字時取第一個。
export async function loadFolding(): Promise<Map<string, string>> {
  const { dicts } = await import('./zhtw/converter');
  const map = new Map<string, string>();
  for (const entry of dicts.STCharacters.split('|')) {
    const [simplified, traditional] = entry.split(' ');
    if (simplified && traditional && traditional !== simplified)
      if (traditional.length === simplified.length && !map.has(traditional))
        map.set(traditional, simplified);
  }
  return map;
}
