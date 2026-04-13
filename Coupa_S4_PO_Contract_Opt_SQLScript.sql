/****** Object:  View [EDW].[VW_Coupa_S4_PO_Contract_Opt]    Script Date: 4/12/2026 8:36:56 PM ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO

Create VIEW [EDW].[VW_Coupa_S4_PO_Contract_Opt] AS 
-- Line-item view (1 record per PO Line) with Contract Information
-- 1. Standardize and Clean Source Data
WITH source_data_with_index AS (
    SELECT
        -- Identifying Attributes
        LTRIM(RTRIM(po_number)) AS po_number_clean,
        CAST(Line_num AS INT) AS line_number,
        CAST([Index] AS BIGINT) AS po_revision_index,
        COALESCE(CASE WHEN ISNUMERIC(internal_revision) = 1 THEN CAST(internal_revision AS INT) ELSE 0 END, 0) AS internal_revision_numeric,

        -- Header and Descriptive Attributes
        Commodity_name,
        Commodity_category,
        Supplier_number,
        account_segment_1,
        account_segment_2,
        account_segment_3,
        account_name,
        Payment_method,
        payment_term_code,
        description,
        Status_PO,
        supplier_display_name,
        created_at,
        updated_at,
        id_requisition_lines,
        order_line_id,
        created_by_fullname,
        updated_by_fullname,

        -- Numeric conversion for measures
        CASE
            WHEN ISNUMERIC(quantity) = 1 THEN CAST(CAST(quantity AS DECIMAL(18,4)) AS INT)
            ELSE NULL
        END AS line_item_quantity_numeric,
        CASE
            WHEN ISNUMERIC(Unit_price_in_usd) = 1 THEN CAST(Unit_price_in_usd AS DECIMAL(18,2))
            ELSE NULL
        END AS line_item_price_usd_numeric,
        CASE
            WHEN ISNUMERIC(total) = 1 THEN CAST(total AS DECIMAL(18,2))
            ELSE NULL
        END AS line_item_total_usd_numeric
    FROM SCA.pen_api_purchase_orders_header_req_lines_tbl
    WHERE po_number IS NOT NULL
      AND LTRIM(RTRIM(po_number)) != ''
),

-- 2. Select the single latest record for each unique PO Line
latest_line_revision AS (
    SELECT
        s.*,
        ROW_NUMBER() OVER (
            PARTITION BY s.po_number_clean, s.line_number
            ORDER BY s.internal_revision_numeric DESC,
                     s.po_revision_index DESC
        ) AS rn
    FROM source_data_with_index s
),

-- 3. Get S4 EKPO data with contract references - LINE LEVEL
distinct_s4_ekpo AS (
    SELECT 
        ep.EBELN,
        ep.EBELP,
        MAX(ep.BSTYP) AS BSTYP,
        MAX(ep.KNTTP) AS KNTTP,
        MAX(ep.KONNR) AS contract_number,
        MAX(ep.KTPNR) AS contract_item
    FROM S4.EKPO ep
    WHERE ep.EBELN IN (SELECT DISTINCT po_number_clean FROM source_data_with_index)
    GROUP BY ep.EBELN, ep.EBELP
),

-- 4. Get S4 EKKO data for PO Headers
distinct_ekko AS (
    SELECT 
        ek.EBELN,
        MAX(ek.BSART) AS BSART,
        MAX(ek.KONNR) AS header_contract_number
    FROM S4.EKKO ek
    WHERE ek.EBELN IN (SELECT DISTINCT po_number_clean FROM source_data_with_index)
    GROUP BY ek.EBELN
),

-- 5. Get all unique contract numbers referenced by POs
referenced_contracts AS (
    SELECT DISTINCT contract_ref
    FROM (
        SELECT contract_number AS contract_ref
        FROM distinct_s4_ekpo
        WHERE contract_number IS NOT NULL
          AND contract_number NOT IN ('', '0000000000', '00000')
        UNION
        SELECT header_contract_number AS contract_ref
        FROM distinct_ekko
        WHERE header_contract_number IS NOT NULL
          AND header_contract_number NOT IN ('', '0000000000', '00000')
    ) contracts
),

-- 6. Get Contract Master Data from EKKO where BSTYP = 'K'
contract_master AS (
    SELECT
        ek.EBELN AS contract_number,
        ek.BSART AS contract_type,
        ek.KDATB AS contract_start_date,
        ek.KDATE AS contract_end_date,
        ek.WAERS AS contract_currency,
        ek.KTWRT AS contract_target_value,
        ek.LIFNR AS contract_vendor,
        ek.EKORG AS purchasing_org,
        ek.EKGRP AS purchasing_group,
        CASE 
            WHEN ek.KDATE >= CAST(GETDATE() AS DATE) THEN 'Active'
            WHEN ek.KDATE < CAST(GETDATE() AS DATE) THEN 'Expired'
            ELSE 'Unknown'
        END AS contract_status
    FROM S4.EKKO ek
    WHERE ek.BSTYP = 'K'
      AND ek.EBELN IN (SELECT contract_ref FROM referenced_contracts)
),

-- 7. Get Contract Item Level Details from EKPO
contract_items AS (
    SELECT
        ep.EBELN AS contract_number,
        ep.EBELP AS contract_item,
        ep.ZWERT AS item_target_value,
        ep.KTMNG AS item_target_quantity,
        ep.MEINS AS item_unit_of_measure
    FROM S4.EKPO ep
    INNER JOIN S4.EKKO ek ON ep.EBELN = ek.EBELN
    WHERE ek.BSTYP = 'K'
      AND ep.EBELN IN (SELECT contract_ref FROM referenced_contracts)
),

-- 8. NEW: Calculate Total Spend per Contract (Header Level)
contract_spend_header AS (
    SELECT 
        COALESCE(ep.contract_number, ek.header_contract_number) AS contract_number,
        SUM(CAST(l.line_item_total_usd_numeric AS DECIMAL(18,2))) AS total_spent
    FROM latest_line_revision l
    LEFT JOIN distinct_s4_ekpo ep 
        ON l.po_number_clean = ep.EBELN 
        AND l.line_number = ep.EBELP
    LEFT JOIN distinct_ekko ek 
        ON l.po_number_clean = ek.EBELN
    WHERE l.rn = 1
      AND COALESCE(ep.contract_number, ek.header_contract_number) IS NOT NULL
      AND COALESCE(ep.contract_number, ek.header_contract_number) NOT IN ('', '0000000000', '00000')
    GROUP BY COALESCE(ep.contract_number, ek.header_contract_number)
),

-- 9. NEW: Calculate Total Spend per Contract Item (Line Level)
contract_spend_item AS (
    SELECT 
        COALESCE(ep.contract_number, ek.header_contract_number) AS contract_number,
        ep.contract_item AS contract_item,
        SUM(CAST(l.line_item_total_usd_numeric AS DECIMAL(18,2))) AS item_spent,
        SUM(l.line_item_quantity_numeric) AS item_qty_ordered
    FROM latest_line_revision l
    LEFT JOIN distinct_s4_ekpo ep 
        ON l.po_number_clean = ep.EBELN 
        AND l.line_number = ep.EBELP
    LEFT JOIN distinct_ekko ek 
        ON l.po_number_clean = ek.EBELN
    WHERE l.rn = 1
      AND COALESCE(ep.contract_number, ek.header_contract_number) IS NOT NULL
      AND COALESCE(ep.contract_number, ek.header_contract_number) NOT IN ('', '0000000000', '00000')
      AND ep.contract_item IS NOT NULL
      AND ep.contract_item NOT IN ('', '00000', '0000000000')
    GROUP BY 
        COALESCE(ep.contract_number, ek.header_contract_number),
        ep.contract_item
)

-- 10. Final Select - Output with Contract Utilization
SELECT
    -- IDENTIFIERS
    l.po_number_clean AS po_number,
    l.line_number,
    l.order_line_id,

    -- S/4 LOOKUPS
    COALESCE(ep.BSTYP, 'Not Found') AS s4_bstyp,
    COALESCE(ep.KNTTP, 'Not Found') AS s4_knttp,
    COALESCE(ek.BSART, 'Not Found') AS s4_bsart,

    -- CONTRACT REFERENCE INFORMATION
    CASE 
        WHEN COALESCE(ep.contract_number, ek.header_contract_number) IN ('', '0000000000', '00000') 
        THEN NULL
        ELSE COALESCE(ep.contract_number, ek.header_contract_number)
    END AS contract_number,
    CASE 
        WHEN ep.contract_item IN ('', '00000', '0000000000') 
        THEN NULL
        ELSE ep.contract_item
    END AS contract_item_number,
    cm.contract_type,
    cm.contract_start_date,
    cm.contract_end_date,
    cm.contract_status,
    cm.contract_currency,
    
    -- CONTRACT AMOUNTS (Target Values)
    CAST(cm.contract_target_value AS DECIMAL(18,2)) AS contract_total_value,
    CAST(ci.item_target_value AS DECIMAL(18,2)) AS contract_item_value,
    CAST(ci.item_target_quantity AS DECIMAL(18,4)) AS contract_item_quantity,
    ci.item_unit_of_measure AS contract_item_uom,
    
    -- CONTRACT UTILIZATION - HEADER LEVEL (NEW)
    CAST(csh.total_spent AS DECIMAL(18,2)) AS contract_total_spent,
    CAST(cm.contract_target_value - COALESCE(csh.total_spent, 0) AS DECIMAL(18,2)) AS contract_remaining_value,
    CASE 
        WHEN cm.contract_target_value > 0 
        THEN CAST((COALESCE(csh.total_spent, 0) / cm.contract_target_value) * 100 AS DECIMAL(5,2))
        ELSE NULL 
    END AS contract_utilization_pct,
    
    -- CONTRACT UTILIZATION - ITEM LEVEL (NEW)
    CAST(csi.item_spent AS DECIMAL(18,2)) AS contract_item_spent,
    CAST(ci.item_target_value - COALESCE(csi.item_spent, 0) AS DECIMAL(18,2)) AS contract_item_remaining_value,
    CASE 
        WHEN ci.item_target_value > 0 
        THEN CAST((COALESCE(csi.item_spent, 0) / ci.item_target_value) * 100 AS DECIMAL(5,2))
        ELSE NULL 
    END AS contract_item_utilization_pct,
    
    -- QUANTITY UTILIZATION (NEW)
    CAST(csi.item_qty_ordered AS DECIMAL(18,4)) AS contract_item_qty_ordered,
    CAST(ci.item_target_quantity - COALESCE(csi.item_qty_ordered, 0) AS DECIMAL(18,4)) AS contract_item_qty_remaining,
    CASE 
        WHEN ci.item_target_quantity > 0 
        THEN CAST((COALESCE(csi.item_qty_ordered, 0) / ci.item_target_quantity) * 100 AS DECIMAL(5,2))
        ELSE NULL 
    END AS contract_item_qty_utilization_pct,
    
    cm.purchasing_org AS contract_purchasing_org,
    cm.purchasing_group AS contract_purchasing_group,
    CASE 
        WHEN COALESCE(ep.contract_number, ek.header_contract_number) IS NOT NULL 
         AND COALESCE(ep.contract_number, ek.header_contract_number) NOT IN ('', '0000000000', '00000')
        THEN 'Yes' 
        ELSE 'No' 
    END AS has_contract_reference,

    -- DESCRIPTIVE ATTRIBUTES
    l.description,
    l.Commodity_name,
    l.Commodity_category,
    l.Supplier_number,
    l.supplier_display_name,
    l.account_name,
    l.account_segment_1,
    l.account_segment_2,
    l.account_segment_3,

    -- DATES AND AUDIT
    CAST(l.created_at AS DATE) AS po_created_date,
    CAST(l.updated_at AS DATE) AS po_updated_date,
    l.created_at,
    l.updated_at,
    l.created_by_fullname AS Created_by,
    l.updated_by_fullname AS Updated_by,

    -- PAYMENT AND STATUS
    l.Payment_method,
    l.payment_term_code,
    l.Status_PO,

    -- MEASURES (Line Item Totals)
    l.line_item_quantity_numeric AS total_quantity,
    CAST(l.line_item_price_usd_numeric AS DECIMAL(18,2)) AS total_unit_price_usd,
    CAST(l.line_item_total_usd_numeric AS DECIMAL(18,2)) AS total_usd,

    -- REQUISITION LINKS
    CAST(l.id_requisition_lines AS NVARCHAR(MAX)) AS all_requisition_lines,
    1 AS distinct_req_count

FROM latest_line_revision l
LEFT JOIN distinct_s4_ekpo ep 
    ON l.po_number_clean = ep.EBELN 
    AND l.line_number = ep.EBELP
LEFT JOIN distinct_ekko ek 
    ON l.po_number_clean = ek.EBELN
LEFT JOIN contract_master cm 
    ON COALESCE(ep.contract_number, ek.header_contract_number) = cm.contract_number
LEFT JOIN contract_items ci
    ON COALESCE(ep.contract_number, ek.header_contract_number) = ci.contract_number
    AND ep.contract_item = ci.contract_item
LEFT JOIN contract_spend_header csh
    ON COALESCE(ep.contract_number, ek.header_contract_number) = csh.contract_number
LEFT JOIN contract_spend_item csi
    ON COALESCE(ep.contract_number, ek.header_contract_number) = csi.contract_number
    AND ep.contract_item = csi.contract_item
WHERE l.rn = 1;
GO

