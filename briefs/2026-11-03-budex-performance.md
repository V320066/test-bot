GetLocDetail
<Param Name="LocationID" Value="LA"/>
Value can be GRAN, LA , STL , OHCO, FCL, BLDV Choose any for performance testing and make them equally used
 
GetAvailable

<Param Name="ShipmentNumber" Value=""/>---- Shipment number
<Param Name="SCAC" Value="SFIK"/>----- Carrier ID
<Param Name="Status" Value="In Transit"/>----- LoadStatus (Tendered, In Transit, Accepted)
<Param Name="StartDate" Value="20261012000000"/>--- startdate
<Param Name="EndDate" Value="20261013235959"/>--- enddate

use the shipment number existing in DB and get carrier and Load status and start and end date in load level same as load status

 
Accept (Tendered, In Transit, Accepted)
<ID>23760093</ID>--- LoadID
<Scac>WENL</Scac>--- CarrierID

use the load id and carrier id in the DB available in db for tendered, in transit and accepted load status
 
Decline (Tendered, In Transit, Accepted)
<ID>23760093</ID>--- LoadID
<Scac>WENL</Scac>--- CarrierID

use the load id and carrier id in the DB available in db for tendered, in transit and accepted load status
 
ArrivalTSPUpd(Tendered, In Transit, Accepted)
<ID>23760093</ID>--- LoadID
<Scac>WENL</Scac>--- CarrierID

use the load id and carrier id in the DB available in db for tendered, in transit and accepted load status
 
ShipTSP (Tendered, In Transit, Accepted)
<ID>23760093</ID>--- LoadID
<Scac>WENL</Scac>--- CarrierID

use the load id and carrier id in the DB available in db for tendered, in transit and accepted load status
 
SET (Tendered, In Transit, Accepted)
<ID>23760093</ID>--- LoadID
<Scac>WENL</Scac>--- CarrierID

use the load id and carrier id in the DB available in db for tendered, in transit and accepted load status
 
TSPUpd (Tendered, In Transit, Accepted)
<ID>23760093</ID>--- LoadID
<Scac>WENL</Scac>--- CarrierID

use the load id and carrier id in the DB available in db for tendered, in transit and accepted load status

I have added payloads in scenario template in budex sheet i have added all payloads and have given what has to be changed for performance testing. combine accept and decilne togther for performance testing and TSPUpd, SET, ShipTSP, ArrivalTSPUpd these named as budex - other and make sure you have to combine together and keep them equally, sent so we have four new performance testing.
four new performance testing are as follows:
1. Accept/Decline
2. BudexOther 
3. GetAvailable
4. GetLocDetail