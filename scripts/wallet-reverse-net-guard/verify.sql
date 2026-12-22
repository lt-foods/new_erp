-- 只讀驗收：1～4 列都要是「通過」，第 5 列是提醒
SELECT 1 AS "序", '沖銷功能是新版' AS "檢查項目",
       CASE WHEN (SELECT md5(regexp_replace(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), '\s+', '', 'g'))
                    FROM pg_proc p
                   WHERE p.oid = to_regprocedure('public.rpc_wallet_reverse(uuid,bigint,text,uuid)')) = '415227b208d0c1535c539c07522f63e6'
            THEN '通過' ELSE '不通過' END AS "結果"
UNION ALL
SELECT 2, '沖銷功能只有一支，沒有重複',
       CASE WHEN (SELECT COUNT(*) FROM pg_proc p
                   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'rpc_wallet_reverse') = 1
            THEN '通過' ELSE '不通過' END
UNION ALL
SELECT 3, '後台帳號照舊可以使用',
       CASE WHEN has_function_privilege('authenticated', to_regprocedure('public.rpc_wallet_reverse(uuid,bigint,text,uuid)'), 'EXECUTE')
            THEN '通過' ELSE '不通過' END
UNION ALL
SELECT 4, '函式照舊用系統身分執行',
       CASE WHEN (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure('public.rpc_wallet_reverse(uuid,bigint,text,uuid)'))
            THEN '通過' ELSE '不通過' END
UNION ALL
SELECT 5, '提醒：退回金額大於扣款的訂單（既有資料，本次沒有更動）',
       COUNT(*)::text || ' 張'
  FROM (SELECT o.tenant_id, o.source_id
          FROM public.wallet_ledger w
          JOIN public.wallet_ledger o ON o.id = COALESCE(w.reverses, w.id)
         WHERE o.type IN ('spend','refund') AND o.source_type = 'customer_order' AND o.source_id IS NOT NULL
         GROUP BY o.tenant_id, o.source_id
        HAVING SUM(w.change) > 0) x
ORDER BY 1;
