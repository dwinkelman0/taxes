mod bracket;
mod inputs;
mod limits;

use bracket::{BracketSchedule, TableStatus, TaxTable};
use clap::Parser;
use inputs::{FilingStatus, Inputs};
use limits::Limits;
use std::fs;

fn newest_available_year() -> u32 {
    fs::read_dir("data")
        .expect("Failed to read data directory")
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .filter_map(|name| name.parse::<u32>().ok())
        .max()
        .expect("No year tables found in data/")
}
fn load_json<T: serde::de::DeserializeOwned>(path: &str) -> T {
    let data = fs::read_to_string(path).unwrap_or_else(|e| panic!("Failed to read {path}: {e}"));
    serde_json::from_str(&data).expect("Failed to parse JSON")
}

#[derive(Parser, Debug)]
#[command(name = "taxes")]
#[command(about = "Calculate federal and California tax burden")]
struct CliArgs {
    #[arg(long, help = "Tax year tables to use (defaults to newest available)")]
    year: Option<u32>,

    #[arg(long, default_value_t = 150_000)]
    income: u32,

    #[arg(long)]
    contribution_401k: Option<u32>,

    #[arg(long)]
    contribution_hsa: Option<u32>,

    #[arg(long, default_value = "single")]
    filing_status: FilingStatus,
}

fn main() {
    let args = CliArgs::parse();

    let year = args.year.unwrap_or_else(newest_available_year);

    let federal_schedule =
        load_json::<BracketSchedule>(&format!("data/{}/federal.json", year));
    let ca_table = load_json::<TaxTable>(&format!("data/{}/california.json", year));
    let limits = load_json::<Limits>(&format!("data/{}/limits.json", year));

    let inputs = Inputs {
        income: args.income,
        contribution_401k: args.contribution_401k,
        contribution_hsa: args.contribution_hsa,
        filing_status: args.filing_status,
    };

    let contribution_401k = inputs.contribution_401k.unwrap_or(limits.max_401k);
    let contribution_hsa = inputs.contribution_hsa.unwrap_or(limits.max_hsa);

    // Calculate CA tax first (SALT depends on this)
    let ca_deduction = *limits
        .ca_standard_deduction
        .get(&format!("{:?}", inputs.filing_status))
        .expect("Invalid filing status for CA standard deduction") as f64;
    let ca_taxable = inputs.income as f64 - contribution_401k as f64 - ca_deduction;
    let ca_tax = ca_table.schedule.get_amount_owed(ca_taxable);

    let fica_ss = limits.social_security.get_amount_owed(inputs.income as f64);
    let fica_medicare = limits.medicare.get_amount_owed(inputs.income as f64);
    let salt_deduction = (limits.max_salt_deduction as f64).min(ca_tax);
    let federal_taxable =
        inputs.income as f64 - contribution_401k as f64 - contribution_hsa as f64 - salt_deduction;
    let federal_tax = federal_schedule.get_amount_owed(federal_taxable);

    let total_tax = federal_tax + ca_tax + fica_ss + fica_medicare;
    let net_income =
        inputs.income as f64 - contribution_401k as f64 - contribution_hsa as f64 - total_tax;

    println!("--- Tax Calculation ({}) ---", year);
    println!("Gross income: ${:.2}", inputs.income as f64);
    println!("401k contribution: ${:.2}", contribution_401k as f64);
    println!("HSA contribution: ${:.2}", contribution_hsa as f64);
    println!("CA standard deduction: ${:.2}", ca_deduction);
    println!("Social Security tax: ${:.2}", fica_ss);
    println!("Medicare tax: ${:.2}", fica_medicare);
    println!("SALT deduction: ${:.2}", salt_deduction);
    println!("Federal taxable income: ${:.2}", federal_taxable);
    println!("CA taxable income: ${:.2}", ca_taxable);
    println!("Federal tax: ${:.2}", federal_tax);
    println!("CA tax: ${:.2}", ca_tax);
    println!("Total tax burden: ${:.2}", total_tax);
    println!("Net income: ${:.2}", net_income);
    if ca_table.status == TableStatus::Estimate {
        println!(
            "Note: {} CA tables are planning estimates, not FTB-final.",
            year
        );
    }
}
