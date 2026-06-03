# MRP Item Data Generator Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a self-contained Business Central data generator that creates MRP-ready items (a configurable Lot-for-Lot / Maximum Qty. split), assigns each a Vendor No., and creates one Location=MAIN Stockkeeping Unit per item with the planning parameters mirrored onto the SKU.

**Architecture:** A new codeunit `99053 "BCPT MRP Data Generator"` owns a resumable, checkpointed pipeline (items reload by `Description` prefix; SKUs guard on existence). It reuses the existing setup table `99050` (extended with an MRP config block) and the existing setup page `99051` (extended with an MRP group + action). It is kept fully separate from the sales-scenario codeunit `99052`, duplicating ~3 small posting-group helpers rather than coupling to it. Planning fields are written on both the Item card and the SKU (Approach A) so MRP plans the items regardless of whether it runs at item or location level.

**Tech Stack:** AL (Business Central), platform/application 28.0, runtime 17.0, AL-Go for GitHub project, ID range 99000–99999.

**Spec:** `docs/superpowers/specs/2026-06-03-mrp-item-data-generator-design.md`

**Verification model:** There is no AL test harness in this repo and a test codeunit is explicitly out of scope. The **verification gate for each task is AL compilation with zero errors**, plus a final manual smoke-run in a BC sandbox. To compile: in VS Code with the AL extension, run **AL: Package** (Ctrl+Shift+B), or build via the AL-Go local build. Expected result each time: *"Compilation completed"* with **0 errors, 0 warnings** related to the changed files.

---

## File Structure

| File | Responsibility | Action |
|---|---|---|
| `src/BCPTDataGenSetup.Table.al` | Persisted config + progress for both scenarios | Modify — add MRP fields + extend `GetOrCreate`/`ResetProgress` |
| `src/BCPTMRPDataGenerator.Codeunit.al` | The MRP generation pipeline | Create |
| `src/BCPTDataGenSetup.Page.al` | Setup UI + run actions | Modify — add MRP group + action |

---

## Task 1: Extend the setup table with the MRP configuration block

**Files:**
- Modify: `src/BCPTDataGenSetup.Table.al`

- [ ] **Step 1: Add the MRP config and progress fields**

In `src/BCPTDataGenSetup.Table.al`, inside the `fields { ... }` block, after the existing `field(55; "Start from Scratch"; ...)`, add:

```al
        field(60; "No. of MRP Items"; Integer)
        {
            Caption = 'No. of MRP Items to Create';
            MinValue = 0;
            InitValue = 100;
        }
        field(61; "% Maximum Qty. Items"; Integer)
        {
            Caption = '% of Items with Maximum Qty. Policy';
            MinValue = 0;
            MaxValue = 100;
            InitValue = 50;
        }
        field(62; "MRP Reorder Point"; Decimal)
        {
            Caption = 'MRP Reorder Point';
            MinValue = 0;
            InitValue = 50;
        }
        field(63; "MRP Maximum Inventory"; Decimal)
        {
            Caption = 'MRP Maximum Inventory';
            MinValue = 0;
            InitValue = 200;
        }
        field(64; "MRP SKU Location Code"; Code[10])
        {
            Caption = 'MRP SKU Location Code';
            TableRelation = Location;
            InitValue = 'MAIN';
        }
        field(70; "MRP Items Generated"; Integer)
        {
            Caption = 'MRP Items Generated (Progress)';
            MinValue = 0;
            Editable = false;
        }
        field(71; "MRP SKUs Generated"; Integer)
        {
            Caption = 'MRP SKUs Generated (Progress)';
            MinValue = 0;
            Editable = false;
        }
```

- [ ] **Step 2: Seed MRP defaults in `GetOrCreate`**

In the same file, in `procedure GetOrCreate()`, inside the `if not Setup.Get('') then begin ... end;` block, after the existing `Setup."Lines per Invoice" := 1000;` line and before `Setup.Insert(true);`, add:

```al
            Setup."No. of MRP Items" := 100;
            Setup."% Maximum Qty. Items" := 50;
            Setup."MRP Reorder Point" := 50;
            Setup."MRP Maximum Inventory" := 200;
            Setup."MRP SKU Location Code" := 'MAIN';
```

- [ ] **Step 3: Zero MRP progress in `ResetProgress`**

In `procedure ResetProgress()`, after the existing `Setup."Sales Invoices Posted" := 0;` line and before `Setup."Start from Scratch" := false;`, add:

```al
        Setup."MRP Items Generated" := 0;
        Setup."MRP SKUs Generated" := 0;
```

- [ ] **Step 4: Compile**

Run: **AL: Package** (Ctrl+Shift+B)
Expected: Compilation completed, 0 errors. (The new fields are referenced by name only here; the codeunit/page consumers come in later tasks.)

- [ ] **Step 5: Commit**

```bash
git add src/BCPTDataGenSetup.Table.al
git commit -m "Add MRP config and progress fields to data gen setup table"
```

---

## Task 2: Create the codeunit skeleton (OnRun + No. Series + helpers)

**Files:**
- Create: `src/BCPTMRPDataGenerator.Codeunit.al`

- [ ] **Step 1: Create the codeunit with OnRun, infrastructure helpers, and progress savers**

Create `src/BCPTMRPDataGenerator.Codeunit.al` with the following complete content. (Tasks 3–5 add the `LoadVendors`/`NextVendor`/`GenerateMRPItems`/`GenerateSKUs` procedures referenced by `OnRun`; until then it will not compile — that is expected and resolved at the end of Task 5. Commit this skeleton anyway as a checkpoint per Step 3.)

```al
namespace Ciellos.Test.Tooling;

using Microsoft.Finance.GeneralLedger.Setup;
using Microsoft.Finance.VAT.Setup;
using Microsoft.Foundation.NoSeries;
using Microsoft.Foundation.UOM;
using Microsoft.Inventory.Item;
using Microsoft.Inventory.Location;
using Microsoft.Inventory.Posting;
using Microsoft.Inventory.Requisition;
using Microsoft.Purchases.Vendor;

codeunit 99053 "BCPT MRP Data Generator"
{
    trigger OnRun()
    var
        Setup: Record "BCPT Data Gen. Setup";
        MRPItemList: List of [Code[20]];
        VendorList: List of [Code[20]];
        MaxQtyTarget: Integer;
    begin
        Setup := Setup.GetOrCreate();

        if Setup."Start from Scratch" then begin
            Setup.ResetProgress();
            Setup := Setup.GetOrCreate();
        end;

        BCPTMRPItemNoSeriesCode := EnsureMRPItemNoSeries();
        LoadVendors(VendorList);
        LastLocationUsed := ResolveLocation(Setup."MRP SKU Location Code");

        // Reload items from a prior run so an interrupted run resumes instead of duplicating
        LoadMRPItemsFromDB('MRP-ITEM-', MRPItemList);

        // Split is by global running index, computed from the configured total — stays exact on resume
        MaxQtyTarget := Round(Setup."No. of MRP Items" * Setup."% Maximum Qty. Items" / 100, 1);

        GenerateMRPItems(
            Setup."No. of MRP Items" - MRPItemList.Count(),
            MaxQtyTarget,
            Setup."MRP Reorder Point",
            Setup."MRP Maximum Inventory",
            VendorList,
            MRPItemList);

        GenerateSKUs(MRPItemList, LastLocationUsed);
    end;

    var
        BCPTMRPItemNoSeriesCode: Code[20];
        VendorIdx: Integer;
        LastLocationUsed: Code[10];

    // Exposes the location the run actually used, so the page can report it
    procedure GetLastLocationUsed(): Code[10]
    begin
        exit(LastLocationUsed);
    end;

    // Creates a dedicated No. Series for MRP items so numbers never collide with existing items
    local procedure EnsureMRPItemNoSeries(): Code[20]
    var
        NoSeries: Record "No. Series";
        NoSeriesLine: Record "No. Series Line";
        SeriesCode: Code[20];
    begin
        SeriesCode := 'MRP-ITEM';
        if NoSeries.Get(SeriesCode) then
            exit(SeriesCode);

        NoSeries.Code := SeriesCode;
        NoSeries.Description := 'TEST MRP Items';
        NoSeries.Insert(true);

        NoSeriesLine."Series Code" := SeriesCode;
        NoSeriesLine."Line No." := 10000;
        NoSeriesLine."Starting No." := 'MRP0000001';
        NoSeriesLine.Validate(Implementation, Enum::"No. Series Implementation"::Sequence);
        NoSeriesLine.Insert(true);
        Commit();

        exit(SeriesCode);
    end;

    // Resolves the SKU location: blank -> MAIN; if MAIN is missing, fall back to the first location
    local procedure ResolveLocation(LocationCode: Code[10]): Code[10]
    var
        Location: Record Location;
    begin
        if LocationCode = '' then
            LocationCode := 'MAIN';
        if Location.Get(LocationCode) then
            exit(LocationCode);
        if Location.FindFirst() then
            exit(Location.Code);
        exit(LocationCode);
    end;

    // Loads MRP item numbers created in a prior run, identified by Description prefix
    local procedure LoadMRPItemsFromDB(DescriptionPrefix: Text[30]; var ItemList: List of [Code[20]])
    var
        Item: Record Item;
    begin
        Item.SetFilter(Description, DescriptionPrefix + '*');
        if Item.FindSet() then
            repeat
                ItemList.Add(Item."No.");
            until Item.Next() = 0;
    end;

    local procedure SaveMRPItemProgress(Count: Integer)
    var
        Setup: Record "BCPT Data Gen. Setup";
    begin
        if Count <= 0 then
            exit;
        if not Setup.Get('') then
            exit;
        Setup."MRP Items Generated" += Count;
        Setup.Modify(true);
        Commit();
    end;

    local procedure SaveMRPSKUProgress(Count: Integer)
    var
        Setup: Record "BCPT Data Gen. Setup";
    begin
        if Count <= 0 then
            exit;
        if not Setup.Get('') then
            exit;
        Setup."MRP SKUs Generated" += Count;
        Setup.Modify(true);
        Commit();
    end;

    local procedure GetGenProdPostingGroup(): Code[20]
    var
        GeneralPostingSetup: Record "General Posting Setup";
    begin
        GeneralPostingSetup.SetFilter("Gen. Prod. Posting Group", '<>%1', '');
        GeneralPostingSetup.SetFilter("Sales Account", '<>%1', '');
        GeneralPostingSetup.SetFilter("COGS Account", '<>%1', '');
        GeneralPostingSetup.SetFilter("Inventory Adjmt. Account", '<>%1', '');
        if GeneralPostingSetup.FindFirst() then
            exit(GeneralPostingSetup."Gen. Prod. Posting Group");
    end;

    local procedure GetInventoryPostingGroup(): Code[20]
    var
        InventoryPostingSetup: Record "Inventory Posting Setup";
    begin
        InventoryPostingSetup.SetFilter("Inventory Account", '<>%1', '');
        InventoryPostingSetup.SetFilter("Location Code", '%1', '');
        if InventoryPostingSetup.FindFirst() then
            exit(InventoryPostingSetup."Invt. Posting Group Code");
    end;

    local procedure GetVATProdPostingGroup(): Code[20]
    var
        VATPostingSetup: Record "VAT Posting Setup";
    begin
        VATPostingSetup.SetFilter("VAT Prod. Posting Group", '<>%1', '');
        VATPostingSetup.SetFilter("VAT %", '<>%1', 0);
        VATPostingSetup.SetRange("VAT Calculation Type", VATPostingSetup."VAT Calculation Type"::"Normal VAT");
        if VATPostingSetup.FindFirst() then
            exit(VATPostingSetup."VAT Prod. Posting Group");
    end;
}
```

- [ ] **Step 2: Compile (expected to fail on missing procedures)**

Run: **AL: Package** (Ctrl+Shift+B)
Expected: Errors of the form *"The name 'LoadVendors' does not exist"*, plus `NextVendor`, `GenerateMRPItems`, `GenerateSKUs`. This confirms the skeleton parses and only the not-yet-written procedures are missing. No other errors should appear.

- [ ] **Step 3: Commit**

```bash
git add src/BCPTMRPDataGenerator.Codeunit.al
git commit -m "Add MRP data generator codeunit skeleton with infrastructure helpers"
```

---

## Task 3: Vendor round-robin (LoadVendors, NextVendor, fallback)

**Files:**
- Modify: `src/BCPTMRPDataGenerator.Codeunit.al`

- [ ] **Step 1: Add the vendor procedures**

In `src/BCPTMRPDataGenerator.Codeunit.al`, after the `GetVATProdPostingGroup` procedure and before the closing `}` of the codeunit, add:

```al
    // Loads all vendor numbers into a round-robin pool; creates a fallback vendor on a clean DB
    local procedure LoadVendors(var VendorList: List of [Code[20]])
    var
        Vendor: Record Vendor;
    begin
        Vendor.SetLoadFields("No.");
        if Vendor.FindSet() then
            repeat
                VendorList.Add(Vendor."No.");
            until Vendor.Next() = 0;

        if VendorList.Count() = 0 then
            VendorList.Add(CreateFallbackVendor());
    end;

    local procedure CreateFallbackVendor(): Code[20]
    var
        Vendor: Record Vendor;
    begin
        if Vendor.Get('TEST-VEND') then
            exit('TEST-VEND');

        Vendor.Init();
        Vendor."No." := 'TEST-VEND';
        Vendor.Insert(true);
        Vendor.Validate(Name, 'TEST Data Gen Vendor');
        Vendor.Modify(true);
        Commit();

        exit('TEST-VEND');
    end;

    // Returns the next vendor in round-robin order, wrapping at the end of the pool
    local procedure NextVendor(var VendorList: List of [Code[20]]): Code[20]
    var
        VendorNo: Code[20];
    begin
        VendorIdx += 1;
        if VendorIdx > VendorList.Count() then
            VendorIdx := 1;
        VendorList.Get(VendorIdx, VendorNo);
        exit(VendorNo);
    end;
```

- [ ] **Step 2: Compile (still expected to fail on item/SKU procedures)**

Run: **AL: Package** (Ctrl+Shift+B)
Expected: Remaining errors only for `GenerateMRPItems` and `GenerateSKUs`. `LoadVendors` and `NextVendor` errors are gone.

- [ ] **Step 3: Commit**

```bash
git add src/BCPTMRPDataGenerator.Codeunit.al
git commit -m "Add round-robin vendor assignment to MRP data generator"
```

---

## Task 4: GenerateMRPItems (item creation with policy split)

**Files:**
- Modify: `src/BCPTMRPDataGenerator.Codeunit.al`

- [ ] **Step 1: Add the GenerateMRPItems procedure**

In `src/BCPTMRPDataGenerator.Codeunit.al`, after the `NextVendor` procedure and before the closing `}` of the codeunit, add:

```al
    // Creates MRP-ready items: first MaxQtyTarget items (by global index) get Maximum Qty.,
    // the remainder get Lot-for-Lot. Resumable via the 'MRP-ITEM-' Description anchor.
    local procedure GenerateMRPItems(Count: Integer; MaxQtyTarget: Integer; ReorderPoint: Decimal; MaxInventory: Decimal; var VendorList: List of [Code[20]]; var ItemList: List of [Code[20]])
    var
        Item: Record Item;
        UnitOfMeasure: Record "Unit of Measure";
        ItemUnitOfMeasure: Record "Item Unit of Measure";
        NoSeriesSingle: Codeunit "No. Series";
        GenProdPostingGroup: Code[20];
        InvPostingGroup: Code[20];
        VATProdPostingGroup: Code[20];
        StartIdx: Integer;
        GlobalIdx: Integer;
        i: Integer;
    begin
        if Count <= 0 then
            exit;

        UnitOfMeasure.FindFirst();
        GenProdPostingGroup := GetGenProdPostingGroup();
        InvPostingGroup := GetInventoryPostingGroup();
        VATProdPostingGroup := GetVATProdPostingGroup();

        // Continue the global index where a prior run left off
        StartIdx := ItemList.Count() + 1;

        for i := 1 to Count do begin
            GlobalIdx := StartIdx + i - 1;

            Item.Init();
            Item."No." := NoSeriesSingle.GetNextNo(BCPTMRPItemNoSeriesCode, WorkDate(), true);
            Item.Insert(true);

            ItemUnitOfMeasure.Init();
            ItemUnitOfMeasure.Validate("Item No.", Item."No.");
            ItemUnitOfMeasure.Validate(Code, UnitOfMeasure.Code);
            ItemUnitOfMeasure.Validate("Qty. per Unit of Measure", 1);
            ItemUnitOfMeasure.Insert(true);

            Item.Validate(Description, 'MRP-ITEM-' + Format(GlobalIdx));
            Item.Validate("Base Unit of Measure", UnitOfMeasure.Code);
            Item.Validate("Gen. Prod. Posting Group", GenProdPostingGroup);
            Item.Validate("Inventory Posting Group", InvPostingGroup);
            Item.Validate("VAT Prod. Posting Group", VATProdPostingGroup);
            Item.Validate("Vendor No.", NextVendor(VendorList));

            if GlobalIdx <= MaxQtyTarget then begin
                Item.Validate("Replenishment System", Item."Replenishment System"::Purchase);
                Item.Validate("Reordering Policy", Item."Reordering Policy"::"Maximum Qty.");
                Item.Validate("Reorder Point", ReorderPoint);
                Item.Validate("Maximum Inventory", MaxInventory);
            end else
                Item.Validate("Reordering Policy", Item."Reordering Policy"::"Lot-for-Lot");

            Item.Modify(true);
            ItemList.Add(Item."No.");

            if i mod 100 = 0 then begin
                SaveMRPItemProgress(100);
                Commit();
            end;
        end;

        // Save any remainder not covered by the mod-100 checkpoints
        SaveMRPItemProgress(Count mod 100);
        Commit();
    end;
```

- [ ] **Step 2: Compile (only GenerateSKUs should remain missing)**

Run: **AL: Package** (Ctrl+Shift+B)
Expected: The only remaining error is *"The name 'GenerateSKUs' does not exist"*. If errors appear on `"Reordering Policy"::"Maximum Qty."`, `"Lot-for-Lot"`, or `"Replenishment System"::Purchase`, the enum member captions differ in this version — open the `Item` symbol (F12 on the field) and use the exact member name shown.

- [ ] **Step 3: Commit**

```bash
git add src/BCPTMRPDataGenerator.Codeunit.al
git commit -m "Add MRP item generation with configurable reordering-policy split"
```

---

## Task 5: GenerateSKUs (Approach A — mirror planning fields onto the SKU)

**Files:**
- Modify: `src/BCPTMRPDataGenerator.Codeunit.al`

- [ ] **Step 1: Add the GenerateSKUs procedure**

In `src/BCPTMRPDataGenerator.Codeunit.al`, after the `GenerateMRPItems` procedure and before the closing `}` of the codeunit, add:

```al
    // Creates one Stockkeeping Unit per item at the given location and mirrors the item's
    // planning parameters onto the SKU (Approach A). Idempotent: skips SKUs that already exist.
    local procedure GenerateSKUs(var ItemList: List of [Code[20]]; LocationCode: Code[10])
    var
        Item: Record Item;
        SKU: Record "Stockkeeping Unit";
        ItemNo: Code[20];
        Created: Integer;
    begin
        if ItemList.Count() = 0 then
            exit;

        foreach ItemNo in ItemList do begin
            // Stockkeeping Unit PK order: Location Code, Item No., Variant Code
            if SKU.Get(LocationCode, ItemNo, '') then
                continue;
            if not Item.Get(ItemNo) then
                continue;

            SKU.Init();
            SKU.Validate("Location Code", LocationCode);
            SKU.Validate("Item No.", ItemNo);
            SKU.Validate("Variant Code", '');
            SKU.Insert(true);

            SKU.Validate("Replenishment System", Item."Replenishment System");
            SKU.Validate("Vendor No.", Item."Vendor No.");
            SKU.Validate("Reordering Policy", Item."Reordering Policy");
            SKU.Validate("Reorder Point", Item."Reorder Point");
            SKU.Validate("Maximum Inventory", Item."Maximum Inventory");
            SKU.Modify(true);

            Created += 1;
            if Created mod 100 = 0 then begin
                SaveMRPSKUProgress(100);
                Commit();
            end;
        end;

        // Save the remainder of newly created SKUs
        SaveMRPSKUProgress(Created mod 100);
        Commit();
    end;
```

- [ ] **Step 2: Compile — full codeunit should now build clean**

Run: **AL: Package** (Ctrl+Shift+B)
Expected: Compilation completed, **0 errors**. If `"Stockkeeping Unit"."Vendor No."` or `"Replenishment System"` errors appear, F12 the `Stockkeeping Unit` table (5700) to confirm the exact field names and adjust.

- [ ] **Step 3: Commit**

```bash
git add src/BCPTMRPDataGenerator.Codeunit.al
git commit -m "Add SKU generation mirroring item planning parameters (Approach A)"
```

---

## Task 6: Extend the setup page with the MRP group and run action

**Files:**
- Modify: `src/BCPTDataGenSetup.Page.al`

- [ ] **Step 1: Add the MRP Data group**

In `src/BCPTDataGenSetup.Page.al`, inside `area(Content)`, after the closing `}` of the existing `group(SalesInvoices) { ... }` and before `group(Progress)`, add:

```al
            group(MRPData)
            {
                Caption = 'MRP Data';

                field("No. of MRP Items"; Rec."No. of MRP Items")
                {
                    ApplicationArea = All;
                    ToolTip = 'Specifies how many MRP-ready items to create.';
                }
                field("% Maximum Qty. Items"; Rec."% Maximum Qty. Items")
                {
                    ApplicationArea = All;
                    ToolTip = 'Specifies the percentage of items that get the Maximum Qty. reordering policy; the remainder get Lot-for-Lot.';
                }
                field("MRP Reorder Point"; Rec."MRP Reorder Point")
                {
                    ApplicationArea = All;
                    ToolTip = 'Specifies the Reorder Point stamped on Maximum Qty. items and their SKUs.';
                }
                field("MRP Maximum Inventory"; Rec."MRP Maximum Inventory")
                {
                    ApplicationArea = All;
                    ToolTip = 'Specifies the Maximum Inventory stamped on Maximum Qty. items and their SKUs.';
                }
                field("MRP SKU Location Code"; Rec."MRP SKU Location Code")
                {
                    ApplicationArea = All;
                    ToolTip = 'Specifies the location used for the Stockkeeping Unit created for each MRP item (e.g. MAIN).';
                }
                field("MRP Items Generated"; Rec."MRP Items Generated")
                {
                    ApplicationArea = All;
                    ToolTip = 'Shows how many MRP items have been generated so far.';
                    Editable = false;
                    Style = Favorable;
                }
                field("MRP SKUs Generated"; Rec."MRP SKUs Generated")
                {
                    ApplicationArea = All;
                    ToolTip = 'Shows how many MRP SKUs have been generated so far.';
                    Editable = false;
                    Style = Favorable;
                }
            }
```

- [ ] **Step 2: Add the Run MRP Data Generator action**

In the same file, inside `area(Processing)`, after the closing `}` of the existing `action(RunGenerator) { ... }`, add:

```al
            action(RunMRPGenerator)
            {
                Caption = 'Run MRP Data Generator';
                ApplicationArea = All;
                Image = Start;
                ToolTip = 'Creates MRP-ready items (Lot-for-Lot / Maximum Qty.), assigns a vendor to each, and creates a Stockkeeping Unit per item at the configured location.';

                trigger OnAction()
                var
                    MRPDataGenerator: Codeunit "BCPT MRP Data Generator";
                begin
                    MRPDataGenerator.Run();
                    Message('MRP data generation completed. SKUs created at location %1.', MRPDataGenerator.GetLastLocationUsed());
                end;
            }
```

- [ ] **Step 3: Compile — full app should build clean**

Run: **AL: Package** (Ctrl+Shift+B)
Expected: Compilation completed, **0 errors, 0 warnings**.

- [ ] **Step 4: Commit**

```bash
git add src/BCPTDataGenSetup.Page.al
git commit -m "Add MRP Data group and Run MRP Data Generator action to setup page"
```

---

## Task 7: Manual smoke test in a BC sandbox

**Files:** none (verification only)

- [ ] **Step 1: Deploy and open the page**

Publish the app to a BC sandbox (F5 / AL: Publish). Open the **BCPT Data Generator Setup** page (search by its name; UsageCategory = Administration).

- [ ] **Step 2: Run with a small, fast configuration**

Set `No. of MRP Items` = 10, `% Maximum Qty. Items` = 50, `MRP SKU Location Code` = MAIN (or another existing location). Choose **Run MRP Data Generator**.
Expected: message *"MRP data generation completed. SKUs created at location MAIN."*; `MRP Items Generated` = 10, `MRP SKUs Generated` = 10.

- [ ] **Step 3: Verify the data**

On the **Items** list, filter Description to `MRP-ITEM-*`. Confirm:
- 10 items exist, each with a non-blank **Vendor No.**
- 5 items have **Reordering Policy = Maximum Qty.** with **Reorder Point = 50** and **Maximum Inventory = 200**.
- 5 items have **Reordering Policy = Lot-for-Lot**.
Open one Maximum Qty. item → **Stockkeeping Units**: confirm a SKU at MAIN exists with the **same** Reordering Policy / Reorder Point / Maximum Inventory / Vendor No. as the item (Approach A).

- [ ] **Step 4: Verify idempotency / resume**

Choose **Run MRP Data Generator** again **without** changing settings.
Expected: no new items or SKUs are created (counts stay at 10/10); no errors. Then set `No. of MRP Items` = 15 and run again.
Expected: 5 additional items (total 15) and 5 additional SKUs (total 15); the new items continue the `MRP-ITEM-11..15` description sequence and the policy split stays at the configured ratio over the full set.

- [ ] **Step 5: (Optional) Confirm MRP considers the items**

Run **Calculate Regenerative Plan** (Planning Worksheet) for the `MRP-ITEM-*` items. Expected: Maximum Qty. items with 0 on-hand below their reorder point produce planning lines; Lot-for-Lot items produce planning lines once demand (sales order / forecast) exists against them.

---

## Self-Review

**Spec coverage:**
- §2 object inventory (table 99050 extend, page 99051 extend, codeunit 99053 new) → Tasks 1, 6, 2–5. ✓
- §3 Approach A (mirror onto SKU) → Task 5 Step 1. ✓
- §4 setup fields (all 7) → Task 1 Step 1; defaults in `GetOrCreate` → Step 2; reset → Step 3. ✓
- §5 pipeline (OnRun, EnsureNoSeries, LoadVendors, LoadMRPItemsFromDB, MaxQtyTarget) → Task 2; GenerateMRPItems → Task 4; GenerateSKUs → Task 5; determinism via running index → Task 4. ✓
- §6 error handling (empty vendor pool fallback → Task 3 `CreateFallbackVendor`; blank/missing location → Task 2 `ResolveLocation`; batched commits → Tasks 4/5; single reset flag → Task 2 OnRun). ✓
- §7 page group + action + completion message with location → Task 6. ✓
- §8 verification points (SKU field names, enum members, MAIN) → flagged inline in Task 4 Step 2, Task 5 Step 2, Task 7 Step 2. ✓
- Out-of-scope items (BOMs/routing/demand/supply, inventory posting, test codeunit) → correctly absent. ✓

**Placeholder scan:** No TBD/TODO; every code step contains complete AL. ✓

**Type/name consistency:** `BCPTMRPItemNoSeriesCode`, `VendorIdx`, `LastLocationUsed` declared in Task 2 and used in Tasks 4/2; `LoadVendors`/`NextVendor`/`GenerateMRPItems`/`GenerateSKUs`/`SaveMRPItemProgress`/`SaveMRPSKUProgress`/`GetLastLocationUsed` signatures match their call sites in `OnRun` and the page action; field names match Task 1 definitions. ✓
