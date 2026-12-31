using System;
using System.Runtime.InteropServices;
public static class DisplaySetup {
 [DllImport("setupapi.dll",SetLastError=true)] static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid g,IntPtr p);
 [DllImport("setupapi.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool SetupDiCreateDeviceInfo(IntPtr h,string n,ref Guid g,string d,IntPtr p,int f,IntPtr data);
 [DllImport("setupapi.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool SetupDiSetDeviceRegistryProperty(IntPtr h,IntPtr data,int k,byte[] v,int len);
 [DllImport("setupapi.dll",SetLastError=true)] static extern bool SetupDiCallClassInstaller(int i,IntPtr h,IntPtr data);
 static void Check(bool ok){if(!ok)throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());}
 public static void Register(){
 var g=new Guid("4D36E968-E325-11CE-BFC1-08002BE10318");
 var h=SetupDiCreateDeviceInfoList(ref g,IntPtr.Zero);
 var d=Marshal.AllocHGlobal(32); Marshal.WriteInt32(d,32);
 Check(SetupDiCreateDeviceInfo(h,"Display",ref g,null,IntPtr.Zero,1,d));
 var b=System.Text.Encoding.Unicode.GetBytes("Root\\MttVDD\0\0");
 Check(SetupDiSetDeviceRegistryProperty(h,d,1,b,b.Length));
 Check(SetupDiCallClassInstaller(25,h,d));
 }
}
