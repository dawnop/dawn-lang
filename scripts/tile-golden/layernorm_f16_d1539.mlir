cuda_tile.module @m {
  entry @layernorm_f16_d1539(%arg0: tile<ptr<f16>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<f32>, %arg4: tile<ptr<f16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 2> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: 0.0> : tile<f32>
    %5 = constant <f32: 0.0> : tile<f32>
    %6 = constant <f32: 0.0> : tile<f32>
    %7, %8, %9 = for %10 in (%1 to %2, step %3) : tile<i32> iter_values(%11 = %4, %12 = %5, %13 = %6) -> (tile<f32>, tile<f32>, tile<f32>) {
      %14 = assume div_by<16>, %arg0 : tile<ptr<f16>>
      %15 = make_tensor_view %14, shape = [8, 1539], strides = [1539, 1] : tensor_view<8x1539xf16, strides=[1539, 1]>
      %16 = make_partition_view %15 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>
      %17, %18, %19 = get_tile_block_id : tile<i32>
      %20, %21 = load_view_tko weak %16[%17, %10] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf16>, token
      %22 = ftof %20 rounding<nearest_even> : tile<1x1024xf16> -> tile<1x1024xf32>
      %23 = constant <i32: 1024> : tile<i32>
      %24 = muli %10, %23 : tile<i32>
      %25 = constant <i32: 1539> : tile<i32>
      %26 = subi %25, %24 : tile<i32>
      %27 = constant <i32: 1024> : tile<i32>
      %28 = mini %27, %26 signed : tile<i32>
      %29 = itof %28 signed rounding<nearest_even> : tile<i32> -> tile<f32>
      %30 = reshape %22 : tile<1x1024xf32> -> tile<1024xf32>
      %31 = reduce %30 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%32: tile<f32>, %33: tile<f32>) {
        %34 = addf %32, %33 rounding<nearest_even> : tile<f32>
        yield %34 : tile<f32>
      }
      %35 = divf %31, %29 rounding<nearest_even> : tile<f32>
      %36 = reshape %35 : tile<f32> -> tile<1x1xf32>
      %37 = broadcast %36 : tile<1x1xf32> -> tile<1x1024xf32>
      %38 = subf %22, %37 rounding<nearest_even> : tile<1x1024xf32>
      %39 = constant <i32: 1024> : tile<i32>
      %40 = muli %10, %39 : tile<i32>
      %41 = reshape %40 : tile<i32> -> tile<1x1xi32>
      %42 = broadcast %41 : tile<1x1xi32> -> tile<1x1024xi32>
      %43 = iota : tile<1xi32>
      %44 = reshape %43 : tile<1xi32> -> tile<1x1xi32>
      %45 = broadcast %44 : tile<1x1xi32> -> tile<1x1024xi32>
      %46 = constant <i32: 0> : tile<1x1024xi32>
      %47 = muli %45, %46 : tile<1x1024xi32>
      %48 = addi %42, %47 : tile<1x1024xi32>
      %49 = iota : tile<1024xi32>
      %50 = reshape %49 : tile<1024xi32> -> tile<1x1024xi32>
      %51 = addi %48, %50 : tile<1x1024xi32>
      %52 = constant <i32: 1539> : tile<1x1024xi32>
      %53 = cmpi less_than %51, %52, signed : tile<1x1024xi32> -> tile<1x1024xi1>
      %54 = constant <f32: 0.0> : tile<1x1024xf32>
      %55 = select %53, %38, %54 : tile<1x1024xi1>, tile<1x1024xf32>
      %56 = mulf %55, %55 rounding<nearest_even> : tile<1x1024xf32>
      %57 = reshape %56 : tile<1x1024xf32> -> tile<1024xf32>
      %58 = reduce %57 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%59: tile<f32>, %60: tile<f32>) {
        %61 = addf %59, %60 rounding<nearest_even> : tile<f32>
        yield %61 : tile<f32>
      }
      %62 = addf %11, %29 rounding<nearest_even> : tile<f32>
      %63 = subf %35, %12 rounding<nearest_even> : tile<f32>
      %64 = constant <f32: 0.0> : tile<f32>
      %65 = cmpf greater_than ordered %11, %64 : tile<f32> -> tile<i1>
      %66 = divf %29, %62 rounding<nearest_even> : tile<f32>
      %67 = mulf %63, %66 rounding<nearest_even> : tile<f32>
      %68 = addf %12, %67 rounding<nearest_even> : tile<f32>
      %69 = select %65, %68, %35 : tile<i1>, tile<f32>
      %70 = constant <f32: 0.0> : tile<f32>
      %71 = cmpf greater_than ordered %11, %70 : tile<f32> -> tile<i1>
      %72 = addf %13, %58 rounding<nearest_even> : tile<f32>
      %73 = mulf %63, %63 rounding<nearest_even> : tile<f32>
      %74 = mulf %11, %29 rounding<nearest_even> : tile<f32>
      %75 = divf %74, %62 rounding<nearest_even> : tile<f32>
      %76 = mulf %73, %75 rounding<nearest_even> : tile<f32>
      %77 = addf %72, %76 rounding<nearest_even> : tile<f32>
      %78 = select %71, %77, %58 : tile<i1>, tile<f32>
      continue %62, %69, %78 : tile<f32>, tile<f32>, tile<f32>
    }
    %79 = constant <f32: 1539.0> : tile<f32>
    %80 = divf %9, %79 rounding<nearest_even> : tile<f32>
    %81 = addf %80, %arg3 rounding<nearest_even> : tile<f32>
    %82 = sqrt %81 rounding<nearest_even> : tile<f32>
    %83 = constant <i32: 0> : tile<i32>
    %84 = assume div_by<16>, %arg0 : tile<ptr<f16>>
    %85 = make_tensor_view %84, shape = [8, 1539], strides = [1539, 1] : tensor_view<8x1539xf16, strides=[1539, 1]>
    %86 = make_partition_view %85 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>
    %87, %88, %89 = get_tile_block_id : tile<i32>
    %90, %91 = load_view_tko weak %86[%87, %83] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf16>, token
    %92 = ftof %90 rounding<nearest_even> : tile<1x1024xf16> -> tile<1x1024xf32>
    %93 = constant <i32: 0> : tile<i32>
    %94 = reshape %8 : tile<f32> -> tile<1x1xf32>
    %95 = broadcast %94 : tile<1x1xf32> -> tile<1x1024xf32>
    %96 = subf %92, %95 rounding<nearest_even> : tile<1x1024xf32>
    %97 = reshape %82 : tile<f32> -> tile<1x1xf32>
    %98 = broadcast %97 : tile<1x1xf32> -> tile<1x1024xf32>
    %99 = divf %96, %98 rounding<nearest_even> : tile<1x1024xf32>
    %100 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %101 = make_tensor_view %100, shape = [1, 1539], strides = [1539, 1] : tensor_view<1x1539xf32, strides=[1539, 1]>
    %102 = make_partition_view %101 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>
    %103, %104 = load_view_tko weak %102[%93, %83] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %105 = mulf %99, %103 rounding<nearest_even> : tile<1x1024xf32>
    %106 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %107 = make_tensor_view %106, shape = [1, 1539], strides = [1539, 1] : tensor_view<1x1539xf32, strides=[1539, 1]>
    %108 = make_partition_view %107 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>
    %109, %110 = load_view_tko weak %108[%93, %83] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %111 = addf %105, %109 rounding<nearest_even> : tile<1x1024xf32>
    %112 = ftof %111 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xf16>
    %113 = assume div_by<16>, %arg4 : tile<ptr<f16>>
    %114 = make_tensor_view %113, shape = [8, 1539], strides = [1539, 1] : tensor_view<8x1539xf16, strides=[1539, 1]>
    %115 = make_partition_view %114 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>
    %116, %117, %118 = get_tile_block_id : tile<i32>
    %119 = constant <i32: 2> : tile<i32>
    %120 = muli %117, %119 : tile<i32>
    %121 = store_view_tko weak %112, %115[%87, %120] token=%0 : tile<1x1024xf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %122 = constant <i32: 1> : tile<i32>
    %123, %124 = load_view_tko weak %86[%87, %122] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf16>, token
    %125 = ftof %123 rounding<nearest_even> : tile<1x1024xf16> -> tile<1x1024xf32>
    %126 = constant <i32: 0> : tile<i32>
    %127 = subf %125, %95 rounding<nearest_even> : tile<1x1024xf32>
    %128 = divf %127, %98 rounding<nearest_even> : tile<1x1024xf32>
    %129, %130 = load_view_tko weak %102[%126, %122] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %131 = mulf %128, %129 rounding<nearest_even> : tile<1x1024xf32>
    %132, %133 = load_view_tko weak %108[%126, %122] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %134 = addf %131, %132 rounding<nearest_even> : tile<1x1024xf32>
    %135 = ftof %134 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xf16>
    %136 = constant <i32: 2> : tile<i32>
    %137 = muli %117, %136 : tile<i32>
    %138 = constant <i32: 1> : tile<i32>
    %139 = addi %137, %138 : tile<i32>
    %140 = store_view_tko weak %135, %115[%87, %139] token=%121 : tile<1x1024xf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
