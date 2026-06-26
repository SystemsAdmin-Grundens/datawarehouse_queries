
WITH
ILEShip AS (
    SELECT ile.[Document No_]            AS [document_no],
           MAX(ile.[Posting Date])       AS [actual_ship_date]
    FROM rudder_bronze.[NAV18$Item_Ledger_Entry] ile
    WHERE ile.[Document No_] <> ''
    GROUP BY ile.[Document No_]
),

ArchiveLatest AS (
    SELECT a.[No_]                       AS [order_no],
           a.[Order Date]                AS [order_date],
           a.[Shipment Date]             AS [shipment_date],
           a.[Requested Delivery Date]   AS [requested_delivery_date],
           ISNULL(a.[Preseason Order],0) AS [preseason_order],
           ROW_NUMBER() OVER (PARTITION BY a.[No_]
                              ORDER BY a.[Version No_] DESC,
                                       a.[Doc_ No_ Occurrence] DESC) AS [rn]
    FROM rudder_bronze.[NAV18$Sales_Header_Archive] a
    WHERE a.[Document Type] = 1          -- Order
),

BackorderOrders AS (
    SELECT sh.[No_] AS [order_no]
    FROM rudder_bronze.[NAV18$Sales_Header] sh
    JOIN rudder_bronze.[NAV18$Sales_Line] sl
         ON sl.[Document No_] = sh.[No_] AND sl.[Document Type] = sh.[Document Type]
    WHERE sh.[Document Type] = 1                                       -- Order
      AND sh.[Shortcut Dimension 2 Code] IN ('WHLSL')
      AND sh.[Gen_ Bus_ Posting Group] IN ('WHOLESALE', 'CLOSE')
      AND sl.[Outstanding Quantity] <> 0                              -- open balance remaining
      AND EXISTS (SELECT 1 FROM rudder_bronze.[NAV18$Sales_Invoice_Header] sih2
                  WHERE sih2.[Order No_] = sh.[No_])                  -- at least one posted invoice
    GROUP BY sh.[No_]
),

MdfDaily AS (
    SELECT u.[mdf_date],
           u.[customer_no],                                              -- NULL = MDF not attributable to a customer (journal-posted)
           SUM(u.[amount])                       AS [mdf_coop_amount]   -- day net per customer; + = spend
    FROM (
        SELECT DISTINCT
               gle.[Entry No_]                   AS [entry_no],
               CAST(gle.[Posting Date] AS DATE)  AS [mdf_date],
               c.[No_]                           AS [customer_no],
               gle.[Amount]                      AS [amount]
        FROM rudder_bronze.[NAV18$G_L_Entry] gle
        LEFT JOIN rudder_bronze.[NAV18$Customer] c ON c.[No_] = gle.[Source No_]
        WHERE gle.[G_L Account No_] = '62050'
    ) u
    GROUP BY u.[mdf_date], u.[customer_no]
),

OrderTag AS (
    SELECT z.[order_no],
           MAX(z.[order_tag])           AS [order_type]
    FROM (
        SELECT [Order No_] AS [order_no], [Order Tag] AS [order_tag]
        FROM rudder_bronze.[NAV18$Sales_Invoice_Header]  WHERE [Order No_] <> ''
        UNION ALL
        SELECT [No_],       [Order Tag]
        FROM rudder_bronze.[NAV18$Sales_Header]         WHERE [Document Type] = 1   -- still-open order
        UNION ALL
        SELECT [No_],       [Order Tag]
        FROM rudder_bronze.[NAV18$Sales_Header_Archive]  WHERE [Document Type] = 1   -- archived (posted) order
    ) z
    WHERE z.[order_tag] IS NOT NULL AND z.[order_tag] <> ''
    GROUP BY z.[order_no]
),

RepRegion AS (
    SELECT [rep_code]                AS [salesperson_code],
           MAX([region])             AS [region],
           MAX([business_region])    AS [business]
    FROM rudder_bronze.[Salesperson_Targets]
    WHERE [rep_code] <> ''
    GROUP BY [rep_code]
),

OrderTagMap AS (
    SELECT [order_tag]                AS [order_tag],
           [nav_erp_mapping]          AS [order_type_name]
    FROM rudder_bronze.[order_tag_mapping]
),

RepCommission AS (
    SELECT [code]                 AS [salesperson_code],     -- <<rep code column>>
           MAX([commission _]) AS [commission_pct]      -- <<commission % column>>
    FROM rudder_bronze.NAV18$Salesperson_Purchaser                    -- <<table name>>
    WHERE [code] <> ''
    GROUP BY [code]
),

BaseFact AS (

    SELECT
        CAST('invoice' AS VARCHAR(20))           AS [doc_category],
        CAST('fulfilled' AS VARCHAR(10))         AS [status],
        sih.[No_]                                AS [document_no],
        sil.[Line No_]                           AS [line_no],
        NULLIF(sih.[Order No_], '')              AS [order_no],
        sih.[Posting Date]                       AS [posting_date],
        sih.[Order Date]                         AS [order_date],
        sih.[Shipment Date]                      AS [shipment_date_hdr],
        CAST(NULL AS DATE)                       AS [requested_delivery_date], -- NOT on Invoice Header (112); from archive below
        ISNULL(sih.[Preseason Order],0)          AS [preseason_order],
        sih.[External Document No_]              AS [external_doc_no],
        ISNULL(NULLIF(sih.[Salesperson Code],''),'unassigned') AS [salesperson_code],
        sih.[Sell-to Customer No_]               AS [sell_to_customer_no],
        sih.[Sell-to Customer Name]              AS [customer_name],
        sih.[Bill-to Customer No_]               AS [bill_to_customer_no],
        sih.[Sell-to County]                     AS [state],
        sih.[Sell-to City]                       AS [city],
        sih.[Sell-to Post Code]                  AS [post_code],
        sih.[Sell-to Country_Region Code]        AS [country_code],
        sih.[Shortcut Dimension 2 Code]          AS [channel],
        sih.[Order Tag]                          AS [order_type],          -- <<CONFIRM>> Order Tag
        sil.[Gen_ Bus_ Posting Group]            AS [gen_bus_posting_group],
        CAST(NULL AS VARCHAR(10))                AS [reason_code],
        CASE WHEN sil.[Type] = '2' then 'posted_items'
        else 'shipping_lines' END                AS [line_type],           -- 2=Item,3=Freight
        sil.[No_]                                AS [item_no],
        sil.[Description 2]                      AS [description_2],       -- "Orange,XL" (color,size)
        /* signed revenue measures (tabs 1-3) */
        sil.[Quantity]                           AS [quantity],
        ROUND((sil.[Unit Price] * sil.[Quantity]) / COALESCE(NULLIF(sih.[Currency Factor],0),1), 2) AS [gross_sales], -- UnitPrice*Qty = GROSS (pre-discount), LCY
        ROUND(sil.[Line Discount Amount] / COALESCE(NULLIF(sih.[Currency Factor],0),1), 2) AS [line_discount_amount], -- LCY
        sil.[Unit Cost (LCY)]                    AS [unit_cost_lcy],
        (sil.[Unit Cost (LCY)] * sil.[Quantity]) AS [cogs],
        /* fulfilment triplet: fully shipped (order=shipped, open=0) */
        sil.[Quantity]                           AS [order_qty],
        sil.[Quantity]                           AS [shipped_qty],
        CAST(0 AS DECIMAL(18,4))                 AS [open_qty],
        ROUND(sil.[Amount] / COALESCE(NULLIF(sih.[Currency Factor],0),1), 2) AS [order_amount],   -- LCY
        ROUND(sil.[Amount] / COALESCE(NULLIF(sih.[Currency Factor],0),1), 2) AS [shipped_amount], -- LCY
        CAST(0 AS DECIMAL(18,4))                 AS [open_amount]
    FROM rudder_bronze.[NAV18$Sales_Invoice_Line]  sil
    JOIN rudder_bronze.[NAV18$Sales_Invoice_Header] sih ON sih.[No_] = sil.[Document No_]
    WHERE sih.[Shortcut Dimension 2 Code] IN ('WHLSL') AND sih.[Gen_ Bus_ Posting Group] in ('WHOLESALE', 'CLOSE') and sil.[Type] in ('2','3')

    UNION ALL

    SELECT
        CAST('credit_return_memo' AS VARCHAR(20)) AS [doc_category],
        CAST('fulfilled' AS VARCHAR(10))         AS [status],
        sch.[No_]                                AS [document_no],
        scl.[Line No_]                           AS [line_no],
        sch.[Return Order No_]                       AS [order_no],
        sch.[Posting Date]                       AS [posting_date],
        CAST(NULL AS DATE)                       AS [order_date],          -- not carried on Cr.Memo Header (114)
        sch.[Shipment Date]                      AS [shipment_date_hdr],
        CAST(NULL AS DATE)                       AS [requested_delivery_date], -- not on Cr.Memo Header (114)
        NULL                                     AS [preseason_order],
        sch.[External Document No_]              AS [external_doc_no],
        ISNULL(NULLIF(sch.[Salesperson Code],''),'unassigned') AS [salesperson_code],
        sch.[Sell-to Customer No_]               AS [sell_to_customer_no],
        sch.[Sell-to Customer Name]              AS [customer_name],
        sch.[Bill-to Customer No_]               AS [bill_to_customer_no],
        sch.[Sell-to County]                     AS [state],
        sch.[Sell-to City]                       AS [city],
        sch.[Sell-to Post Code]                  AS [post_code],
        sch.[Sell-to Country_Region Code]        AS [country_code],
        sch.[Shortcut Dimension 2 Code]          AS [channel],
        rot.[order_type]                         AS [order_type],          -- returns inherit the ORIGINAL order's Order Tag (item-application chain)
        scl.[Gen_ Bus_ Posting Group]            AS [gen_bus_posting_group],
        sch.[Reason Code]                        AS [reason_code],         -- returns-by-reason
        CASE when scl.[Type] ='2' THEN 'returns' else NULL END AS [line_type],
        scl.[No_]                                AS [item_no],
        scl.[Description 2]                      AS [description_2],
        (-1.0 * scl.[Quantity])                  AS [quantity],
        ROUND((-1.0 * scl.[Unit Price] * scl.[Quantity]) / COALESCE(NULLIF(sch.[Currency Factor],0),1), 2) AS [gross_sales], -- negated GROSS
        ROUND((-1.0 * scl.[Line Discount Amount]) / COALESCE(NULLIF(sch.[Currency Factor],0),1), 2) AS [line_discount_amount], -- LCY
        scl.[Unit Cost (LCY)]                    AS [unit_cost_lcy],
        (-1.0 * scl.[Unit Cost (LCY)] * scl.[Quantity]) AS [cogs],
        CAST(0 AS DECIMAL(18,4))                 AS [order_qty],           -- returns aren't order demand
        CAST(0 AS DECIMAL(18,4))                 AS [shipped_qty],
        CAST(0 AS DECIMAL(18,4))                 AS [open_qty],
        CAST(0 AS DECIMAL(18,4))                 AS [order_amount],
        CAST(0 AS DECIMAL(18,4))                 AS [shipped_amount],
        CAST(0 AS DECIMAL(18,4))                 AS [open_amount]
    FROM rudder_bronze.[NAV18$Sales_Cr_Memo_Line]  scl
    JOIN rudder_bronze.[NAV18$Sales_Cr_Memo_Header] sch ON sch.[No_] = scl.[Document No_]
    /* returns inherit order type from the original sale: line -> ILE -> shipment -> order tag */
    LEFT JOIN rudder_bronze.[NAV18$Item_Ledger_Entry]     rile ON rile.[Entry No_] = scl.[Appl_-from Item Entry]
    LEFT JOIN source.[NAV18$SalesShipmentHeader] rssh ON rssh.[No_]       = rile.[Document No_]
    LEFT JOIN OrderTag                           rot  ON rot.[order_no]   = rssh.[Order No_]
    WHERE sch.[Shortcut Dimension 2 Code] IN ('WHLSL') AND sch.[Gen_ Bus_ Posting Group] in ('WHOLESALE', 'CLOSE')
      AND (sch.[Return Order No_] <> '' AND sch.[Return Order No_] IS NOT NULL)  and [Type] ='2'                        -- physical returns only

    UNION ALL

    SELECT
        CAST('order' AS VARCHAR(20))             AS [doc_category],
        CASE WHEN sh.[Status] = 0 THEN 'open' ELSE 'released' END AS [status],
        sh.[No_]                                 AS [document_no],
        sl.[Line No_]                            AS [line_no],
        sh.[No_]                                 AS [order_no],            -- the order IS the doc
        NULL                                     AS [posting_date],        -- not posted
        sh.[Order Date]                          AS [order_date],
        sh.[Shipment Date]                       AS [shipment_date_hdr],
        sh.[Requested Delivery Date]             AS [requested_delivery_date],
        ISNULL(sh.[Preseason Order],0)           AS [preseason_order],
        sh.[External Document No_]               AS [external_doc_no],
        ISNULL(NULLIF(sh.[Salesperson Code],''),'unassigned') AS [salesperson_code],
        sh.[Sell-to Customer No_]                AS [sell_to_customer_no],
        sh.[Sell-to Customer Name]               AS [customer_name],
        sh.[Bill-to Customer No_]                AS [bill_to_customer_no],
        sh.[Sell-to County]                      AS [state],
        sh.[Sell-to City]                        AS [city],
        sh.[Sell-to Post Code]                   AS [post_code],
        sh.[Sell-to Country_Region Code]         AS [country_code],
        sh.[Shortcut Dimension 2 Code]           AS [channel],
        sh.[Order Tag]                           AS [order_type],
        sl.[Gen_ Bus_ Posting Group]             AS [gen_bus_posting_group],
        CAST(NULL AS VARCHAR(10))                AS [reason_code],
        CASE
            WHEN sl.[Type] = 3 THEN 'shipping_lines'      -- freight (matches INV; excluded from item-master join)
            WHEN SH.[Status] = 0 THEN 'open_item'
            WHEN SH.[Status] = 1 THEN 'released_item'
            END                                     AS [line_type],
        sl.[No_]                                 AS [item_no],
        sl.[Description 2]                       AS [description_2],
        CAST(NULL AS DECIMAL(18,4))              AS [quantity],            -- no posted revenue
        ROUND((sl.[Unit Price] * sl.[Outstanding Quantity]) / COALESCE(NULLIF(sh.[Currency Factor],0),1), 2) AS [gross_sales], -- open demand at GROSS
        ROUND(sl.[Line Discount Amount] / COALESCE(NULLIF(sh.[Currency Factor],0),1), 2) AS [line_discount_amount],
        CAST(NULL AS DECIMAL(18,4))              AS [unit_cost_lcy],
        CAST(NULL AS DECIMAL(18,4))              AS [cogs],
        sl.[Outstanding Quantity]                AS [order_qty],           -- OUTSTANDING only (see partial rule)
        CAST(0 AS DECIMAL(18,4))                 AS [shipped_qty],
        sl.[Outstanding Quantity]                AS [open_qty],
        sl.[Outstanding Amount (LCY)]            AS [order_amount],
        CAST(0 AS DECIMAL(18,4))                 AS [shipped_amount],
        sl.[Outstanding Amount (LCY)]            AS [open_amount]
    FROM rudder_bronze.[NAV18$Sales_Line]  sl
    JOIN rudder_bronze.[NAV18$Sales_Header] sh ON sh.[No_] = sl.[Document No_]
                                      AND sh.[Document Type] = sl.[Document Type]
    WHERE sh.[Document Type] = 1                                  -- Order
      AND sh.[Status] IN (0, 1)  -- Open, Released only
      AND sl.[Type] IN (2, 3) -- 2=Item, 3=Freight (matches INV branch)
      AND sh.[Shortcut Dimension 2 Code] IN ('WHLSL') AND sh.[Gen_ Bus_ Posting Group] in ('WHOLESALE', 'CLOSE')
      AND sl.[Outstanding Quantity] <> 0                          -- still-open balance only

    UNION ALL

    SELECT 
        CAST('mdf' AS VARCHAR(20))               AS [doc_category],
        CAST('mdf' AS VARCHAR(10))               AS [status],
        CONVERT(VARCHAR(8), md.[mdf_date], 112)
            + '-' + ISNULL(md.[customer_no],'NONE') AS [document_no],    -- yyyymmdd + customer, unique per day×customer
        0                                        AS [line_no],
        NULL                                     AS [order_no],
        md.[mdf_date]                            AS [posting_date],       -- its OWN date -> date filter works
        CAST(NULL AS DATE)                       AS [order_date],
        CAST(NULL AS DATE)                       AS [shipment_date_hdr],
        CAST(NULL AS DATE)                       AS [requested_delivery_date],
        NULL                                     AS [preseason_order],
        NULL                                     AS [external_doc_no],
        'unassigned'                             AS [salesperson_code],   -- G/L Entry has no rep (MDF by customer, not by rep)
        md.[customer_no]                         AS [sell_to_customer_no],-- MDF reduction by customer (from G/L Source No_)
        mcust.[Name]                             AS [customer_name],
        NULL                                     AS [bill_to_customer_no],
        NULL                                     AS [state],
        NULL                                     AS [city],
        NULL                                     AS [post_code],
        NULL                                     AS [country_code],
        'WHLSL'                                  AS [channel],            -- show on the wholesale dashboard
        NULL                                     AS [order_type],
        NULL                                     AS [gen_bus_posting_group],
        NULL                                     AS [reason_code],
        NULL                                     AS [line_type],
        NULL                                     AS [item_no],
        NULL                                     AS [description_2],
        CAST(NULL AS DECIMAL(18,4))              AS [quantity],
        md.[mdf_coop_amount]                     AS [gross_sales],        -- carrier -> split to mdf_coop_amount in final SELECT
        CAST(NULL AS DECIMAL(18,4))              AS [line_discount_amount],
        CAST(NULL AS DECIMAL(18,4))              AS [unit_cost_lcy],
        CAST(NULL AS DECIMAL(18,4))              AS [cogs],
        CAST(0 AS DECIMAL(18,4))                 AS [order_qty],
        CAST(0 AS DECIMAL(18,4))                 AS [shipped_qty],
        CAST(0 AS DECIMAL(18,4))                 AS [open_qty],
        CAST(0 AS DECIMAL(18,4))                 AS [order_amount],
        CAST(0 AS DECIMAL(18,4))                 AS [shipped_amount],
        CAST(0 AS DECIMAL(18,4))                 AS [open_amount]
    FROM MdfDaily md
    LEFT JOIN rudder_bronze.[NAV18$Customer] mcust ON mcust.[No_] = md.[customer_no]   -- MDF customer name
),

/* ---------- first-ever posted WHOLESALE invoice per customer (new-account test) -- */
FirstInvoice AS (
    SELECT sih.[Sell-to Customer No_]            AS [customer_no],
           MIN(sih.[Posting Date])               AS [first_invoice_date]
    FROM rudder_bronze.[NAV18$Sales_Invoice_Header] sih
    WHERE sih.[Posting Date] >= '1900-01-01'
      AND sih.[Shortcut Dimension 2 Code] IN ('WHLSL')
      AND sih.[Gen_ Bus_ Posting Group] IN ('WHOLESALE', 'CLOSE')
    GROUP BY sih.[Sell-to Customer No_]
)
SELECT  
    COALESCE(rr.[business], 'NA')                AS [business],    
    /* ---- keys / lineage / lifecycle ---- */
    bf.[doc_category],
    bf.[status],                                                 -- Open | Released | Fulfilled
    bf.[document_no],
    bf.[line_no],
    bf.[order_no],
    COALESCE(bf.[order_no], bf.[doc_category] + '|' + bf.[document_no]) AS [order_key], -- order_key is same as order_no if not present then it will have doc_category

    /* ---- DATES (transactional + period helpers + fulfilment dates) ---- */
    CAST(bf.[posting_date] AS DATE)              AS [posting_date],
    DATEPART(YEAR,  bf.[posting_date])           AS [posting_year],
    DATEPART(MONTH, bf.[posting_date])           AS [posting_month],
    /* season is posting-driven, but open/released ORDERS aren't posted -> fall back to order_date */
    CASE WHEN COALESCE(bf.[posting_date], bf.[order_date]) IS NULL THEN NULL
         WHEN DATEPART(MONTH, COALESCE(bf.[posting_date], bf.[order_date])) <= 6 THEN 'spring' ELSE 'fall' END
        + CASE WHEN COALESCE(bf.[posting_date], bf.[order_date]) IS NULL THEN ''
               ELSE CAST(DATEPART(YEAR, COALESCE(bf.[posting_date], bf.[order_date])) AS VARCHAR(4)) END AS [season],
    CAST(bf.[order_date] AS DATE)                AS [order_date],
    CAST(bf.[shipment_date_hdr] AS DATE)         AS [shipment_date],
        CAST(NULL AS DATE) AS [requested_shipment_date],
    CAST(NULL AS DATE) AS [actual_date],
    CAST(NULL AS DATE) AS [otif_date],
    CAST(NULL AS VARCHAR(20)) AS [delivery_status],
    CAST(NULL AS INT) AS [days_late],
    /* ---- fulfilment status (derived from the dates above) ---- */
    CASE WHEN bo.[order_no] IS NOT NULL THEN 'Yes' ELSE 'No' END  AS [backorder_flag], -- open qty>0 AND posted invoice exists (partial)
    CASE WHEN bf.[status] <> 'fulfilled'
          AND UPPER(ISNULL(bf.[external_doc_no],'')) LIKE '%PLACEHOLDER%'
         THEN 'soft' ELSE 'hard' END             AS [demand_type],        -- fulfilled always Hard

    /* ---- rep / territory / region (region+business from Salesperson_Targets; agency from SalesTerritories) ---- */
    bf.[salesperson_code],
    sp.[Name]                                    AS [salesperson_name],
    st.[SalesGroupKey]                           AS [sales_group],         -- agency rollup (still from SalesTerritories)        -- from Salesperson_Targets
       COALESCE(rr.[region], 'unmapped')            AS [region],              -- from Salesperson_Targets (rep-driven; aligns with target attainment)
    rc.[commission_pct]                          AS [commission_percentage], -- rep's commission rate (whole-number %, e.g. 4 = 4%)
    /* ---- account / customer (customer_first_invoice_date is a customer attr) ---- */
    bf.[sell_to_customer_no],
    bf.[customer_name],
    bf.[bill_to_customer_no],
    CAST(fi.[first_invoice_date] AS DATE)        AS [customer_first_invoice_date],
    cust.[Customer Disc_ Group]                  AS [customer_disc_group],

    /* ---- geography ---- */
    bf.[country_code],
    bf.[state],
    bf.[city],
    CASE WHEN bf.[country_code] IN ('US', 'USA') AND LEN(bf.[post_code]) > 5
         THEN LEFT(bf.[post_code], 5)
         ELSE bf.[post_code] END                  AS [post_code],
    dma.[dma_code],
    dma.[dma_description],

    /* ---- channel / order-type / line attributes ---- */
    bf.[channel],
    otm.[order_type_name]                                        AS [order_type], -- numeric [Order Tag] mapped to name via order_tag_mapping
    bf.[gen_bus_posting_group],
    bf.[preseason_order],
    bf.[reason_code],

    /* ---- product (color/size split out of Description 2 = "Orange,XL") ---- */
    bf.[line_type],
    bf.[item_no],
    itm.[Item Category Code]                     AS [item_category_code],
    itm.[Product Group Code]                     AS [product_group_code],
    itm.[Description]                            AS [item_description],
    bf.[description_2],
    LTRIM(RTRIM(CASE WHEN CHARINDEX(',', bf.[description_2]) > 0
              THEN LEFT(bf.[description_2], CHARINDEX(',', bf.[description_2]) - 1)
              ELSE bf.[description_2] END))      AS [color],
    LTRIM(RTRIM(CASE WHEN CHARINDEX(',', bf.[description_2]) > 0
              THEN SUBSTRING(bf.[description_2], CHARINDEX(',', bf.[description_2]) + 1, 50)
              ELSE NULL END))                    AS [size],

    /* ---- QUANTITIES (all together) ---- */
    bf.[quantity],                                               -- signed posted qty (fulfilled)
    bf.[order_qty],
    bf.[shipped_qty],
    bf.[open_qty],
        CAST(NULL AS DECIMAL(18,4)) AS [late_qty],
    /* ---- AMOUNTS (all together) ---- */
    CASE WHEN bf.[doc_category] = 'mdf' THEN NULL ELSE bf.[gross_sales] END AS [gross_sales], -- UnitPrice*Qty GROSS (sales rows); net = gross_sales - line_discount_amount
    bf.[line_discount_amount],                                   -- normal item/markdown discount (prompt-pay = separate file)
    CASE WHEN bf.[doc_category] = 'mdf' THEN bf.[gross_sales] ELSE NULL END AS [mdf_coop_amount], -- MDF/co-op from G/L 62050, only on MDF rows (+ = net spend); plain SUM is safe
    /* commission = (gross_sales - discount) * rate. Computed on every non-MDF row, so it
       follows the sign automatically: + on invoices, - on returns (clawback), projected on
       open orders. NULL for MDF. /100.0 because the rate is a whole-number %. */
    CASE WHEN bf.[doc_category] = 'mdf' THEN NULL
         ELSE ROUND((bf.[gross_sales] - ISNULL(bf.[line_discount_amount],0)) * (rc.[commission_pct] / 100.0), 2)
    END                                          AS [commission],
    bf.[unit_cost_lcy],
    bf.[cogs],
    bf.[order_amount],
    bf.[shipped_amount],
    bf.[open_amount]
INTO rudder_silver.repsales_main
FROM BaseFact bf
LEFT JOIN main.[SalesTerritories]                     st   ON st.[SalesPersonKey]  = bf.[salesperson_code]
LEFT JOIN RepRegion                                   rr   ON rr.[salesperson_code] = bf.[salesperson_code]
LEFT JOIN RepCommission                               rc   ON rc.[salesperson_code] = bf.[salesperson_code]
LEFT JOIN OrderTagMap                                 otm  ON otm.[order_tag]      = bf.[order_type]
LEFT JOIN rudder_bronze.[NAV18$Salesperson_Purchaser] sp   ON sp.[Code]            = bf.[salesperson_code]
LEFT JOIN rudder_bronze.[NAV18$Item]                         itm  ON itm.[No_]            = bf.[item_no]
                                                          AND bf.[line_type] IN ('posted_items','returns','open_item','released_item') -- item lines only (NAV Type 2); not shipping_lines/MDF
LEFT JOIN rudder_bronze.[NAV18$Customer]                     cust ON cust.[No_]           = bf.[sell_to_customer_no]
LEFT JOIN FirstInvoice                                fi   ON fi.[customer_no]      = bf.[sell_to_customer_no]
LEFT JOIN BackorderOrders                             bo   ON bo.[order_no]         = bf.[order_no]
LEFT JOIN ArchiveLatest                               arc  ON arc.[order_no]        = bf.[order_no] AND arc.[rn] = 1 AND bf.[status] = 'fulfilled'
LEFT JOIN ILEShip                                     ile  ON ile.[document_no]     = bf.[document_no] AND bf.[status] = 'fulfilled'
LEFT JOIN rudder_bronze.[DMA_Mapping]                 dma  ON bf.[country_code] IN ('US', 'USA')
                                                          AND CAST(dma.[zip_code] AS NVARCHAR(20)) =
                                                              CASE WHEN LEN(bf.[post_code]) > 5
                                                                   THEN LEFT(bf.[post_code], 5)
                                                                   ELSE bf.[post_code] END
                                                                   where coalesce(posting_date,bf.order_date) >='2025-01-01'